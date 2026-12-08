#include "Recognition.hpp"

#include <sqlite3.h>

#include <algorithm>
#include <cmath>
#include <stdexcept>
#include <vector>

namespace desktop {
namespace {

class Query {
public:
    Query(sqlite3* db, const char* sql) : db_(db) {
        if (sqlite3_prepare_v2(db_, sql, -1, &statement_, nullptr) != SQLITE_OK) {
            throw std::runtime_error(sqlite3_errmsg(db_));
        }
    }

    ~Query() { sqlite3_finalize(statement_); }

    bool next() const {
        const int result = sqlite3_step(statement_);
        if (result == SQLITE_ROW) return true;
        if (result == SQLITE_DONE) return false;
        throw std::runtime_error(sqlite3_errmsg(db_));
    }

    void bindTrack(unsigned track) const { sqlite3_bind_int64(statement_, 1, track); }
    int integer(int column) const { return sqlite3_column_int(statement_, column); }
    double number(int column) const { return sqlite3_column_double(statement_, column); }
    std::string text(int column) const {
        const auto* value = sqlite3_column_text(statement_, column);
        return value ? reinterpret_cast<const char*>(value) : "";
    }

private:
    sqlite3* db_;
    sqlite3_stmt* statement_ = nullptr;
};

constexpr const char* baseCues = "SELECT a, b, zh, src FROM cue WHERE n = ? ORDER BY a";
constexpr const char* policeCues = "SELECT a, b, zh, src FROM cue WHERE canon_id = "
                                    "(SELECT canon_id FROM tracks WHERE n = ?) ORDER BY a";

} // namespace

class Recognition::Subtitles {
public:
    Subtitles(const std::filesystem::path& path, bool police) : query_(police ? policeCues : baseCues) {
        sqlite3* db = nullptr;
        const int result = sqlite3_open_v2(path.c_str(), &db, SQLITE_OPEN_READONLY, nullptr);
        db_.reset(db);
        if (result != SQLITE_OK) throw std::runtime_error("无法打开字幕库 " + path.string());
        Query schema(db_.get(), query_);
    }

    std::vector<double> durations() const {
        Query maxTrack(db_.get(), "SELECT COALESCE(MAX(n), 0) FROM tracks");
        const int max = maxTrack.next() ? maxTrack.integer(0) : 0;
        if (max <= 0 || max > 2'000'000) throw std::runtime_error("字幕库音轨编号无效");
        std::vector<double> result(static_cast<size_t>(max) + 1);
        Query tracks(db_.get(), "SELECT n, duration FROM tracks");
        while (tracks.next()) {
            const int n = tracks.integer(0);
            const double duration = tracks.number(1);
            if (n > 0 && n <= max && std::isfinite(duration) && duration > 0) result[n] = duration;
        }
        return result;
    }

    void setCue(SubtitleFrame& frame, unsigned track, double position) {
        if (track != cachedTrack_) {
            std::vector<Cue> cues;
            Query query(db_.get(), query_);
            query.bindTrack(track);
            while (query.next()) {
                cues.push_back({query.number(0), query.number(1), query.text(2), query.text(3)});
            }
            cues_ = std::move(cues);
            cachedTrack_ = track;
        }
        const auto after = std::upper_bound(cues_.begin(), cues_.end(), position,
            [](double seconds, const Cue& cue) { return seconds < cue.start; });
        if (after != cues_.begin() && position < (after - 1)->end) {
            frame.chinese = (after - 1)->chinese;
            frame.original = (after - 1)->original;
        }
    }

private:
    struct Cue { double start; double end; std::string chinese; std::string original; };
    std::unique_ptr<sqlite3, decltype(&sqlite3_close)> db_{nullptr, sqlite3_close};
    const char* query_;
    std::vector<Cue> cues_;
    unsigned cachedTrack_ = 0;
};

Recognition::Recognition(const std::filesystem::path& basePacks, int sampleRate) {
    const std::array names{"radio", "music", "npc"};
    std::vector<std::shared_ptr<gamesub::FpIndex>> indices;
    for (size_t i = 0; i < names.size(); ++i) {
        const auto path = basePacks / names[i];
        std::string error;
        auto index = std::make_shared<gamesub::FpIndex>();
        if (!index->open((path / "fp_index.bin").string(), error)) throw std::runtime_error(error);
        subtitles_[i] = std::make_unique<Subtitles>(path / "subtitles.sqlite", false);
        index->set_track_durations(subtitles_[i]->durations());
        indices.push_back(std::move(index));
    }
    session_ = std::make_unique<gamesub::RecognitionSession>(std::move(indices), sampleRate, 1,
        std::vector<int>{0, 0, static_cast<int>(gamesub::LibDomainRole::NPC)});
    session_->configure(-70.0, 9, 1.55, 2.5);
    session_->configure_advanced(static_cast<int>(gamesub::SensitivityMode::EXTREME), 3);
    const auto conversations = basePacks / "npc" / "conversations.bin";
    std::string error;
    if (std::filesystem::exists(conversations) && !session_->attach_npc_conversations(conversations.string(), error)) {
        throw std::runtime_error(error);
    }
}

Recognition::~Recognition() = default;

void Recognition::validatePolicePack(const std::filesystem::path& pack) {
    Subtitles subtitles(pack / "subtitles.sqlite", true);
    gamesub::PoliceMatcher matcher;
    std::string error;
    if (!matcher.open((pack / "fp_index.bin").string(), pack.string(), subtitles.durations(), error)) {
        throw std::runtime_error(error);
    }
}

void Recognition::enablePolice(const std::filesystem::path& pack) {
    if (!subtitles_[policeLibrary]) {
        auto subtitles = std::make_unique<Subtitles>(pack / "subtitles.sqlite", true);
        std::string error;
        if (!session_->attach_police((pack / "fp_index.bin").string(), pack.string(), subtitles->durations(),
                policeLibrary, error)) {
            throw std::runtime_error(error);
        }
        subtitles_[policeLibrary] = std::move(subtitles);
    }
    session_->set_police_enabled(true);
    policeEnabled_ = true;
}

void Recognition::disablePolice() {
    session_->set_police_enabled(false);
    policeEnabled_ = false;
}

void Recognition::push(const float* samples, size_t frames) {
    session_->push_float(samples, frames);
}

SubtitleFrame Recognition::update(double now) {
    if (now >= nextStep_) {
        latest_ = session_->step(now);
        latestTime_ = now;
        nextStep_ = now + (policeEnabled_ ? 0.25 : 0.42);
    }

    // The tracker can coast on its last foreground match briefly after a library is switched off.
    const bool useBackground = !policeEnabled_ && latest_.lib_index == policeLibrary;
    SubtitleFrame frame;
    frame.state = static_cast<gamesub::TrackerState>(useBackground ? latest_.bg_state : latest_.state);
    frame.library = useBackground ? latest_.bg_lib_index : latest_.lib_index;
    frame.levelDb = latest_.level_db;
    frame.stepMs = latest_.match_ms;
    const auto track = useBackground ? latest_.bg_track_n : latest_.track_n;
    const auto position = useBackground ? latest_.bg_pos_sec : latest_.pos_sec;
    if (frame.state == gamesub::TrackerState::LOCKED && track && frame.library < subtitles_.size()) {
        auto& subtitles = subtitles_[frame.library];
        if (subtitles) subtitles->setCue(frame, track, position + std::max(0.0, now - latestTime_));
    }
    return frame;
}

} // namespace desktop
