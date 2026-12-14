#pragma once

#include "render.hpp"

#include <hyprland/src/desktop/DesktopTypes.hpp>
#include <hyprland/src/render/Framebuffer.hpp>

#include <chrono>
#include <cstdint>
#include <optional>
#include <span>
#include <unordered_map>
#include <vector>

namespace prism {

// Draws windows and their subsurfaces into a bounded compositor-owned GPU
// texture. Call once per invalid preview on the compositor thread, outside an
// active render context. The caller controls the cache lifetime.
// `scale` is the fraction of the monitor's size (capped at 1600 on the long side). With a
// transparent background the picture holds only the windows, so the wallpaper can be
// drawn behind it (full quality); otherwise it is filled with a dark colour (lite).
// `buffer`, when given, is drawn into again if it fits, so a live face allocates nothing.
[[nodiscard]] std::optional<FaceTexture> captureWorkspace(PHLWORKSPACE workspace, double scale = 0.4,
                                                          bool transparentBackground = false,
                                                          SP<Render::IFramebuffer>* buffer = nullptr);

[[nodiscard]] PHLWORKSPACE findWorkspace(WorkspaceId id);

struct ContentStats {
    std::uint64_t captured = 0;
    std::uint64_t failed = 0;
    std::uint64_t reused = 0;
};

// One preview texture per workspace. refresh() renders, so it must run outside
// the render pass (a Lua callback, not the render-stage hook).
//
// A face is re-captured when it was invalidated, when it is `forced`, or when
// it is older than maxAge. While the cube is open, LiveFaces asks for redraw()
// of the faces whose windows drew something. `forced` is the workspace the
// gesture starts on, which therefore never shows an old picture.
class ContentCache {
public:
    static constexpr std::chrono::milliseconds maxAge{2000};

    // How new pictures are made. A change of either drops every picture: they were made
    // for the old setting.
    void configure(double scale, bool transparentBackground) noexcept;
    void invalidateAll() noexcept;
    void refresh(std::span<const WorkspaceId> workspaces, std::optional<WorkspaceId> forced);
    // Draw these faces again now, leaving the others alone.
    void redraw(std::span<const WorkspaceId> workspaces);
    // Forget faces whose workspace is not listed: they hold GPU memory for nothing.
    void retain(std::span<const WorkspaceId> workspaces);
    void clear() noexcept;

    [[nodiscard]] std::span<const FaceTexture> textures() const noexcept { return faces_; }
    [[nodiscard]] ContentStats stats() const noexcept { return stats_; }

private:
    struct Meta {
        std::chrono::steady_clock::time_point captured;
        bool dirty = true;
        SP<Render::IFramebuffer> buffer;
    };

    bool capture(WorkspaceId id);
    void drop(WorkspaceId id) noexcept;

    double scale_ = 0.4;
    bool transparent_ = false;
    std::vector<FaceTexture> faces_;
    std::unordered_map<WorkspaceId, Meta> meta_;
    ContentStats stats_;
};

} // namespace prism
