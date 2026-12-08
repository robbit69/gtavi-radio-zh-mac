#pragma once

#include "recognition_session.hpp"

#include <array>
#include <filesystem>
#include <memory>
#include <string>

namespace desktop {

struct SubtitleFrame {
    gamesub::TrackerState state = gamesub::TrackerState::SEARCHING;
    unsigned library = 0;
    std::string chinese;
    std::string original;
    double levelDb = -100.0;
    double stepMs = 0.0;
};

class Recognition {
public:
    Recognition(const std::filesystem::path& basePacks, int sampleRate);
    ~Recognition();

    static void validatePolicePack(const std::filesystem::path& pack);
    void enablePolice(const std::filesystem::path& pack);
    void disablePolice();
    void push(const float* samples, size_t frames);
    SubtitleFrame update(double now);

private:
    class Subtitles;
    static constexpr unsigned policeLibrary = 3;
    std::array<std::unique_ptr<Subtitles>, policeLibrary + 1> subtitles_;
    std::unique_ptr<gamesub::RecognitionSession> session_;
    gamesub::StepSnapshot latest_;
    double latestTime_ = 0.0;
    double nextStep_ = 0.0;
    bool policeEnabled_ = false;
};

} // namespace desktop
