#include "SubtitleShare.hpp"

#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>

#include <cerrno>
#include <chrono>
#include <stdexcept>
#include <string_view>
#include <system_error>
#include <utility>

namespace desktop {
namespace {

class Socket {
public:
    explicit Socket(int fd) : fd_(fd) {}
    ~Socket() { if (fd_ >= 0) close(fd_); }
    int get() const { return fd_; }
    int release() { return std::exchange(fd_, -1); }

private:
    int fd_;
};

bool setNonblocking(int fd) {
    int flags = fcntl(fd, F_GETFL, 0);
    return flags >= 0 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0;
}

std::string receiveHeaders(int fd) {
    constexpr size_t maxHeaders = 8192;
    using Clock = std::chrono::steady_clock;
    auto deadline = Clock::now() + std::chrono::milliseconds(350);
    std::string incoming;
    char buffer[2048];
    while (incoming.size() < maxHeaders) {
        int wait = static_cast<int>(
            std::chrono::duration_cast<std::chrono::milliseconds>(deadline - Clock::now()).count());
        if (wait <= 0) return {};
        pollfd ready{fd, POLLIN, 0};
        if (poll(&ready, 1, wait) <= 0) return {};
        auto size = recv(fd, buffer, sizeof(buffer), 0);
        if (size < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) continue;
        if (size <= 0) return {};
        incoming.append(buffer, static_cast<size_t>(size));
        if (incoming.size() <= maxHeaders && incoming.find("\r\n\r\n") != std::string::npos) return incoming;
    }
    return {};
}

void sendResponse(int fd, std::string_view status, std::string_view type, const std::string& body) {
    std::string reply = "HTTP/1.1 ";
    reply.append(status);
    reply.append("\r\nContent-Type: ").append(type);
    reply.append("\r\nContent-Length: ").append(std::to_string(body.size()));
    reply.append("\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\n"
                 "X-Content-Type-Options: nosniff\r\n"
                 "Content-Security-Policy: default-src 'none'; script-src 'unsafe-inline'; "
                 "style-src 'unsafe-inline'; connect-src 'self'; base-uri 'none'; frame-ancestors 'none'\r\n"
                 "Connection: close\r\n\r\n");
    reply.append(body);

    std::string_view pending = reply;
    using Clock = std::chrono::steady_clock;
    auto deadline = Clock::now() + std::chrono::milliseconds(350);
    while (!pending.empty()) {
        int wait = static_cast<int>(
            std::chrono::duration_cast<std::chrono::milliseconds>(deadline - Clock::now()).count());
        if (wait <= 0) return;
        pollfd writable{fd, POLLOUT, 0};
        if (poll(&writable, 1, wait) <= 0) return;
#ifdef MSG_NOSIGNAL
        auto sent = send(fd, pending.data(), pending.size(), MSG_NOSIGNAL);
#else
        auto sent = send(fd, pending.data(), pending.size(), 0);
#endif
        if (sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) continue;
        if (sent <= 0) return;
        pending.remove_prefix(static_cast<size_t>(sent));
    }
}

} // namespace

bool isPrivateIPv4(const std::string& address) {
    in_addr ip{};
    if (inet_pton(AF_INET, address.c_str(), &ip) != 1) return false;
    const auto n = ntohl(ip.s_addr);
    return (n >> 24) == 10 || (n >> 20) == 0xac1 || (n >> 16) == 0xc0a8;
}

SubtitleShare::SubtitleShare(const std::string& address, std::string token, std::string page)
    : address_(address), route_("/share/" + token + "/"), page_(std::move(page)) {
    if (!isPrivateIPv4(address) && address != "127.0.0.1") {
        throw std::invalid_argument("无可用的局域网地址");
    }
    sockaddr_in endpoint{};
    endpoint.sin_family = AF_INET;
    inet_pton(AF_INET, address.c_str(), &endpoint.sin_addr);

    Socket listener(socket(AF_INET, SOCK_STREAM, 0));
    if (listener.get() < 0 || !setNonblocking(listener.get()) ||
        bind(listener.get(), reinterpret_cast<const sockaddr*>(&endpoint), sizeof(endpoint)) < 0 ||
        listen(listener.get(), 16) < 0) {
        throw std::system_error(errno, std::generic_category(), "无法开启字幕共享");
    }
    socklen_t length = sizeof(endpoint);
    if (getsockname(listener.get(), reinterpret_cast<sockaddr*>(&endpoint), &length) < 0) {
        throw std::system_error(errno, std::generic_category(), "无法获取共享端口");
    }
    port_ = ntohs(endpoint.sin_port);
    listener_ = listener.get();
    worker_ = std::thread([this] { serve(); });
    listener.release();
}

SubtitleShare::~SubtitleShare() {
    stopping_ = true;
    worker_.join();
    close(listener_);
}

std::string SubtitleShare::url() const {
    return "http://" + address_ + ":" + std::to_string(port_) + route_;
}

void SubtitleShare::publish(std::string json) {
    std::lock_guard lock(stateMutex_);
    state_ = std::move(json);
}

void SubtitleShare::serve() {
    while (!stopping_) {
        pollfd ready{listener_, POLLIN, 0};
        if (poll(&ready, 1, 100) <= 0 || !(ready.revents & POLLIN) || stopping_) continue;
        Socket client(accept(listener_, nullptr, nullptr));
        if (client.get() < 0 || !setNonblocking(client.get())) continue;
#ifdef SO_NOSIGPIPE
        int enabled = 1;
        if (setsockopt(client.get(), SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof(enabled)) < 0) continue;
#endif
        respond(client.get());
    }
}

void SubtitleShare::respond(int client) {
    const std::string request = receiveHeaders(client);
    if (stopping_ || request.empty()) return;
    std::string_view first(request.data(), request.find("\r\n"));
    const size_t separator = first.find(' ', 4);
    if (!first.starts_with("GET ") || separator == std::string_view::npos) {
        sendResponse(client, "405 Method Not Allowed", "text/plain", "");
        return;
    }
    std::string_view path = first.substr(4, separator - 4);
    if (path == route_) {
        sendResponse(client, "200 OK", "text/html; charset=utf-8", page_);
    } else if (path == route_ + "state") {
        std::string snapshot;
        {
            std::lock_guard lock(stateMutex_);
            snapshot = state_;
        }
        sendResponse(client, "200 OK", "application/json; charset=utf-8", snapshot);
    } else {
        sendResponse(client, "404 Not Found", "text/plain; charset=utf-8",
                     "请从 Mac 重新获取字幕链接。");
    }
}

} // namespace desktop
