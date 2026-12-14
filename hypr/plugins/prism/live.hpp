#pragma once

#include "render.hpp"

#include <hyprland/src/desktop/DesktopTypes.hpp>
#include <hyprland/src/helpers/signal/Signal.hpp>
#include <hyprland/src/managers/eventLoop/EventLoopManager.hpp>

#include <functional>
#include <set>
#include <span>
#include <unordered_map>
#include <vector>

class CWLSurfaceResource;

namespace prism {

// Keeps the faces of the open cube moving. It listens for the windows of the faces on screen
// drawing something, so a face is redrawn only then, and it asks hidden windows to carry on:
// Hyprland tells a window on a hidden workspace that it is suspended and sends it no frame
// events, so a video there would stop.
class LiveFaces {
public:
    // `redraw` runs on the compositor thread, outside a render, with the workspaces to redraw.
    explicit LiveFaces(std::function<void(std::span<const WorkspaceId>)> redraw);

    // The workspaces on screen now. Call once per rendered frame while the cube is open.
    void watch(std::span<const WorkspaceId> shown);
    // Stop listening, drop the queued redraw and suspend hidden windows again. Cheap when idle.
    void stop() noexcept;
    // Windows currently kept awake although their workspace is hidden.
    [[nodiscard]] std::size_t awake() const noexcept { return awake_.size(); }

private:
    struct Watched {
        WorkspaceId workspace = 0;
        Hyprutils::Memory::CWeakPointer<CWLSurfaceResource> surface;
        CHyprSignalListener commit;
    };

    void changed(WorkspaceId workspace) noexcept;
    void run() noexcept;

    std::function<void(std::span<const WorkspaceId>)> redraw_;
    std::unordered_map<const CWLSurfaceResource*, Watched> watched_;
    std::vector<PHLWINDOWREF> awake_;
    std::set<WorkspaceId> shown_;
    std::set<WorkspaceId> dirty_;
    UP<SEventLoopDoLaterLock> job_;
    bool queued_ = false;
};

} // namespace prism
