#include "live.hpp"
#include "content.hpp"

#include <algorithm>

#include <hyprland/src/desktop/state/GlobalWindowController.hpp>
#include <hyprland/src/desktop/state/WindowState.hpp>
#include <hyprland/src/desktop/view/window/Window.hpp>
#include <hyprland/src/helpers/time/Time.hpp>
#include <hyprland/src/protocols/core/Compositor.hpp>
#include <hyprland/src/workspace/HLWorkspace.hpp>

namespace prism {

LiveFaces::LiveFaces(std::function<void(std::span<const WorkspaceId>)> redraw) : redraw_(std::move(redraw)) {}

void LiveFaces::changed(WorkspaceId workspace) noexcept {
    try {
        dirty_.insert(workspace);
        // Several windows drawing before the compositor is idle again share one redraw.
        if (queued_ || !g_pEventLoopManager)
            return;
        job_ = g_pEventLoopManager->doLaterLock([this] { run(); });
        queued_ = true;
    } catch (...) {
    }
}

void LiveFaces::run() noexcept {
    queued_ = false;
    try {
        const std::vector<WorkspaceId> ids{dirty_.begin(), dirty_.end()};
        dirty_.clear();
        if (!ids.empty())
            redraw_(ids);
    } catch (...) {
    }
}

void LiveFaces::watch(std::span<const WorkspaceId> shown) {
    const std::set<WorkspaceId> now{shown.begin(), shown.end()};
    const auto time = Time::steadyNow();
    std::set<const CWLSurfaceResource*> seen;
    std::set<WorkspaceId> differs; // a window appeared, left or moved: nothing was committed

    for (const auto id : now) {
        const auto workspace = findWorkspace(id);
        if (!workspace)
            continue;
        const bool hidden = !workspace->visible();
        for (const auto& window : Desktop::windowState()->windows()) {
            if (!window || !window->mapped() || window->isHidden() || window->m_workspace != workspace)
                continue;
            const auto view = window->wlSurface();
            const auto root = view ? view->resource() : nullptr;
            if (!root)
                continue;
            if (hidden) {
                window->setSuspended(false);
                if (std::ranges::none_of(awake_, [&](const PHLWINDOWREF& ref) { return ref.lock() == window; }))
                    awake_.emplace_back(window);
            }
            root->breadthfirst(
                [&](SP<CWLSurfaceResource> surface, const Vector2D&, void*) {
                    seen.insert(surface.get());
                    auto& entry = watched_[surface.get()];
                    if (!entry.commit || entry.workspace != id || entry.surface.expired()) {
                        if (shown_.contains(id))
                            differs.insert(id);
                        entry.workspace = id;
                        entry.surface = surface;
                        entry.commit = surface->m_events.commit.listen([this, id] { changed(id); });
                    }
                    // Hyprland sends these itself for the workspace on screen.
                    if (hidden)
                        surface->frame(time);
                },
                nullptr);
        }
    }

    for (auto it = watched_.begin(); it != watched_.end();) {
        if (seen.contains(it->first)) {
            ++it;
            continue;
        }
        if (now.contains(it->second.workspace))
            differs.insert(it->second.workspace);
        it = watched_.erase(it);
    }
    // A face that comes into view later may have changed while nobody was listening.
    if (!shown_.empty())
        for (const auto id : now)
            if (!shown_.contains(id))
                differs.insert(id);
    shown_ = now;
    for (const auto id : differs)
        changed(id);
}

void LiveFaces::stop() noexcept {
    job_.reset();
    queued_ = false;
    watched_.clear();
    shown_.clear();
    dirty_.clear();
    if (awake_.empty())
        return;
    awake_.clear();
    try {
        // Hyprland's own rule decides again who is suspended.
        if (Desktop::globalWindowController())
            Desktop::globalWindowController()->updateSuspendedStates();
    } catch (...) {
    }
}

} // namespace prism
