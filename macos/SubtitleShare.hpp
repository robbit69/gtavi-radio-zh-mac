#pragma once

#include <atomic>
#include <cstdint>
#include <mutex>
#include <string>
#include <thread>

namespace desktop {

bool isPrivateIPv4(const std::string& address);

class SubtitleShare {
public:
    SubtitleShare(const std::string& address, std::string token, std::string page);
    ~SubtitleShare();

    SubtitleShare(const SubtitleShare&) = delete;
    SubtitleShare& operator=(const SubtitleShare&) = delete;

    std::string url() const;
    void publish(std::string json);

private:
    void serve();
    void respond(int client);

    std::string address_;
    std::string route_;
    std::string page_;
    std::uint16_t port_ = 0;
    int listener_ = -1;
    std::atomic<bool> stopping_ = false;
    std::thread worker_;
    std::mutex stateMutex_;
    std::string state_ = R"({"status":"等待 Mac 开始监听","chinese":"","original":""})";
};

} // namespace desktop
