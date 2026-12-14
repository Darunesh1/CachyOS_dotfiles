#include "content.hpp"
#include "live.hpp"
#include "core.hpp"
#include "render.hpp"
#include "pointer.hpp"
#include "swipe.hpp"

#include <hyprland/src/plugins/PluginAPI.hpp>
#include <hyprland/src/pointer/PointerManager.hpp>
#include <hyprland/src/state/MonitorState.hpp>
#include <hyprland/src/workspace/HLWorkspace.hpp>
#include <hyprland/src/render/Renderer.hpp>
#include <hyprland/src/managers/SessionLockManager.hpp>
#include <hyprland/src/state/WorkspaceState.hpp>
#include <hyprland/src/managers/input/InputManager.hpp>
#include <hyprland/src/output/Monitor.hpp>
#include <linux/input-event-codes.h>
#include <lua.hpp>

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <limits>
#include <set>
#include <stdexcept>
#include <string_view>

namespace {

constexpr auto PRISM_NAMESPACE = "prism";

constexpr std::string_view versionWithoutPatch(std::string_view version) {
    return version.substr(0, version.rfind('.'));
}

constexpr auto makeBuildAbi() {
    constexpr std::string_view parts[]{
        GIT_COMMIT_HASH,
        "_aq_", versionWithoutPatch(AQUAMARINE_VERSION),
        "_hu_", versionWithoutPatch(HYPRUTILS_VERSION),
        "_hg_", versionWithoutPatch(HYPRGRAPHICS_VERSION),
        "_hc_", versionWithoutPatch(HYPRCURSOR_VERSION),
        "_hlg_", versionWithoutPatch(HYPRLANG_VERSION),
    };
    constexpr auto size = [](const auto& values) {
        std::size_t total = 1;
        for (const auto part : values)
            total += part.size();
        return total;
    }(parts);
    std::array<char, size> abi{};
    std::size_t position = 0;
    for (const auto part : parts)
        for (const auto character : part)
            abi[position++] = character;
    return abi;
}

// The pre-load check reads this string from the ELF file without loading it.
[[gnu::used, gnu::section(".prism_abi")]] constexpr auto BUILD_ABI = makeBuildAbi();

HANDLE pluginHandle = nullptr;
prism::Core core;
prism::FaceRenderer renderer;
prism::ContentCache content;
void redrawFaces(std::span<const prism::WorkspaceId> workspaces) noexcept;
prism::LiveFaces live{redrawFaces};
std::vector<CHyprSignalListener> invalidators;
std::vector<CHyprSignalListener> swipeListeners;
prism::SwipeRouter swipeRouter;
std::vector<CHyprSignalListener> pointerListeners;
prism::PointerRouter pointerRouter;
// Buttons whose PRESS was swallowed while the cube was open. Hyprland drops the press from
// its bookkeeping when cancelled, so the matching release must be swallowed too, and a
// release whose press was NOT swallowed must pass: otherwise an application would be left
// thinking the button is still down.
std::set<std::uint32_t> swallowedButtons;
std::uint64_t clicksOwned = 0;
std::optional<prism::Drop> pendingDrop; // a window dropped on a workspace, until Lua moves it
std::optional<prism::Reorder> pendingReorder; // a workspace dropped on another, until Lua renumbers
std::uint32_t lastSwipeMs = 0;
std::uint64_t swipesOwned = 0;
CHyprSignalListener renderListener;
CHyprSignalListener preCheckListener;
std::chrono::steady_clock::time_point lastFrame;
std::uint64_t missingContext = 0;
std::uint64_t lockedContext = 0;
std::uint64_t closedState = 0;
// Timing, for the nested stress test and for you: how long Prism spends per frame while
// it is drawing, and how long a refresh of the pictures takes at gesture start.
std::uint64_t frameCount = 0, frameNsTotal = 0, frameNsMax = 0;
std::uint64_t captureNsLast = 0, captureNsMax = 0;
std::uint64_t liveRedraws = 0, liveRedrawNsLast = 0, liveRedrawNsMax = 0;

struct Stopwatch {
    std::chrono::steady_clock::time_point start = std::chrono::steady_clock::now();
    [[nodiscard]] std::uint64_t ns() const {
        return static_cast<std::uint64_t>(
            std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now() - start).count());
    }
};

void noteCapture(std::uint64_t ns) noexcept {
    captureNsLast = ns;
    captureNsMax = std::max(captureNsMax, ns);
}

// Everything below runs inside the compositor: nothing may throw out of it.
void requestFrame() noexcept;

// Game Mode lets a fullscreen game go straight to the screen (direct scanout), where nothing
// of the cube can be drawn. A software cursor blocks that, so one is held while the cube is
// open, and only then.
std::vector<PHLMONITORREF> composed;

void holdComposition(bool hold) noexcept {
    try {
        if (!Pointer::mgr() || hold != composed.empty())
            return;
        if (hold) {
            if (!State::monitorState())
                return;
            for (const auto& monitor : State::monitorState()->monitors()) {
                if (!monitor)
                    continue;
                composed.emplace_back(monitor);
                Pointer::mgr()->lockSoftwareForMonitor(monitor);
            }
            return;
        }
        for (const auto& ref : composed)
            if (const auto monitor = ref.lock())
                Pointer::mgr()->unlockSoftwareForMonitor(monitor);
        composed.clear();
    } catch (...) {
    }
}

void invalidate() noexcept {
    content.invalidateAll();
    // A window may have left a hidden workspace: a frame lets the live faces notice.
    if (core.snapshot().phase != prism::Phase::Closed)
        requestFrame();
}

// A monitor going away mid-swipe: drop pictures sized for it and close the overview.
void resetAll() noexcept {
    try {
        core.reset();
        swipeRouter.reset();
        pointerRouter.reset();
        swallowedButtons.clear();
        pendingDrop.reset();
        pendingReorder.reset();
        live.stop();
        holdComposition(false);
        content.clear();
        lastFrame = {};
    } catch (...) {
    }
}

void installInvalidators() {
    auto& events = Event::bus()->m_events;
    invalidators.push_back(events.window.open.listen([](PHLWINDOW) { invalidate(); }));
    invalidators.push_back(events.window.close.listen([](PHLWINDOW) { invalidate(); }));
    invalidators.push_back(events.window.destroy.listen([](PHLWINDOWREF) { invalidate(); }));
    invalidators.push_back(events.window.moveToWorkspace.listen([](PHLWINDOW, PHLWORKSPACE) { invalidate(); }));
    invalidators.push_back(events.window.floating.listen([](PHLWINDOW) { invalidate(); }));
    invalidators.push_back(events.window.fullscreen.listen([](PHLWINDOW) { invalidate(); }));
    invalidators.push_back(events.workspace.createdLate.listen([](PHLWORKSPACEREF) { invalidate(); }));
    invalidators.push_back(events.workspace.removed.listen([](PHLWORKSPACEREF) { invalidate(); }));
    invalidators.push_back(events.monitor.destroyMon.listen([](PHLMONITOR) { resetAll(); }));
    invalidators.push_back(events.monitor.removed.listen([](PHLMONITOR) { resetAll(); }));
    // NOT monitor.layoutChanged: measured, it also fires when a window opens (the tiling
    // layout changed), which closed the cube under the user's hands.
}

// One place that applies a quality tier, so the renderer and the picture cache never
// disagree about it. Cheap when unchanged.
void applyQuality(prism::Quality quality) noexcept {
    try {
        renderer.setQuality(quality);
        if (quality != prism::Quality::Full)
            live.stop();
        content.configure(prism::captureScale(quality), quality == prism::Quality::Full);
    } catch (...) {
    }
}

// Labels under the faces: text sized to the screen, the current workspace in the accent colour.
void prepareLabels(prism::WorkspaceId origin) noexcept {
    try {
        int pixels = 20;
        if (const auto workspace = prism::findWorkspace(origin))
            if (const auto monitor = workspace->m_monitor.lock())
                pixels = static_cast<int>(std::lround(monitor->m_transformedSize.y * 0.022));
        renderer.prepareLabels(content.textures(), origin, pixels);
    } catch (...) {
    }
}

void requestFrame() noexcept {
    if (!State::monitorState() || !g_pHyprRenderer)
        return;
    for (const auto& monitor : State::monitorState()->monitors())
        if (monitor)
            g_pHyprRenderer->damageMonitor(monitor);
}

// Three-finger swipes while the cube is open (see swipe.hpp). Hyprland drops a swipe
// event whose `cancelled` flag is set before its own gesture code sees it, so setting it
// for every event of an owned swipe keeps the real workspace swipe from also running.
// Nothing here may throw into the compositor; on any error the swipe is not owned.
// The cursor as a fraction of the monitor it is on, the coordinates the faces are projected
// in. False when it cannot be worked out, in which case the click is simply not ours.
bool cursorOnOutput(double& x, double& y) noexcept {
    if (!g_pInputManager || !State::monitorState())
        return false;
    const auto cursor = g_pInputManager->getMouseCoordsInternal();
    for (const auto& monitor : State::monitorState()->monitors()) {
        if (!monitor || monitor->m_size.x < 1 || monitor->m_size.y < 1)
            continue;
        const auto local = cursor - monitor->m_position;
        if (local.x >= 0 && local.y >= 0 && local.x < monitor->m_size.x && local.y < monitor->m_size.y) {
            x = local.x / monitor->m_size.x;
            y = local.y / monitor->m_size.y;
            return true;
        }
    }
    return false;
}

bool sessionLocked() noexcept {
    return !g_pSessionLockManager || g_pSessionLockManager->isSessionLocked();
}

// Clicks and scrolling while the cube is open (see pointer.hpp). Same rules as the swipe: all
// or nothing per click, nothing throws into the compositor, the cursor still moves.
void installPointer() {
    auto& mouse = Event::bus()->m_events.input.mouse;
    // Which window is under a point of a workspace's picture: the topmost one that holds it.
    pointerRouter.setWindowFinder([](prism::WorkspaceId workspace, double u, double v) -> std::optional<prism::WindowRect> {
        const auto faces = content.textures();
        const auto face = std::ranges::find(faces, workspace, &prism::FaceTexture::workspace);
        if (face == faces.end())
            return std::nullopt;
        for (auto it = face->windowRects.rbegin(); it != face->windowRects.rend(); ++it)
            if (u >= it->x && u <= it->x + it->w && v >= it->y && v <= it->y + it->h)
                return *it;
        return std::nullopt;
    });
    // The cursor keeps moving (this event is never cancelled); a drag only needs to follow it.
    pointerListeners.push_back(mouse.move.listen([](Vector2D, Event::SCallbackInfo&) {
        try {
            if (!pointerRouter.pressedNow())
                return;
            double x = 0, y = 0;
            if (cursorOnOutput(x, y) && pointerRouter.move(core, x, y))
                requestFrame();
        } catch (...) {
            pointerRouter.reset();
        }
    }));
    pointerListeners.push_back(mouse.button.listen([](IPointer::SButtonEvent e, Event::SCallbackInfo& info) {
        try {
            if (e.state == WL_POINTER_BUTTON_STATE_PRESSED) {
                if (sessionLocked() || swipeRouter.owning() || core.snapshot().phase != prism::Phase::Open)
                    return;
                double x = 0, y = 0;
                if (e.button == BTN_LEFT && !cursorOnOutput(x, y))
                    return;
                if (e.button == BTN_LEFT)
                    pointerRouter.press(core, x, y);
                swallowedButtons.insert(e.button);
                info.cancelled = true;
                return;
            }
            // Release: ours only when its press was.
            if (swallowedButtons.erase(e.button) == 0)
                return;
            info.cancelled = true;
            if (e.button == BTN_LEFT) {
                double x = 0, y = 0;
                const bool known = cursorOnOutput(x, y);
                if (known && pointerRouter.release(core, x, y)) {
                    ++clicksOwned;
                    if (const auto drop = pointerRouter.takeDrop())
                        pendingDrop = drop;
                    if (const auto reorder = pointerRouter.takeReorder())
                        pendingReorder = reorder;
                    lastFrame = {};
                    requestFrame();
                } else {
                    pointerRouter.reset();
                }
            }
        } catch (...) {
            pointerRouter.reset();
        }
    }));
    pointerListeners.push_back(mouse.axis.listen([](IPointer::SAxisEvent e, Event::SCallbackInfo& info) {
        try {
            if (sessionLocked() || swipeRouter.owning())
                return;
            const bool wheel = e.source == WL_POINTER_AXIS_SOURCE_WHEEL;
            if (pointerRouter.scroll(core, e.delta, wheel, e.timeMs)) {
                info.cancelled = true;
                requestFrame();
            }
        } catch (...) {
            pointerRouter.reset();
        }
    }));
}

void installSwipe() {
    auto& swipe = Event::bus()->m_events.gesture.swipe;
    swipeListeners.push_back(swipe.begin.listen([](IPointer::SSwipeBeginEvent e, Event::SCallbackInfo& info) {
        try {
            lastSwipeMs = e.timeMs;
            if (!g_pSessionLockManager || g_pSessionLockManager->isSessionLocked()) {
                swipeRouter.reset();
                return;
            }
            if (swipeRouter.begin(core, e.fingers)) {
                info.cancelled = true;
                ++swipesOwned;
            }
        } catch (...) {
            swipeRouter.reset();
        }
    }));
    swipeListeners.push_back(swipe.update.listen([](IPointer::SSwipeUpdateEvent e, Event::SCallbackInfo& info) {
        try {
            const auto dt = e.timeMs > lastSwipeMs ? static_cast<double>(e.timeMs - lastSwipeMs) / 1000.0 : 0.0;
            lastSwipeMs = e.timeMs;
            if (swipeRouter.update(core, e.delta.x, e.delta.y, dt)) {
                info.cancelled = true;
                requestFrame();
            }
        } catch (...) {
            swipeRouter.reset();
        }
    }));
    swipeListeners.push_back(swipe.end.listen([](IPointer::SSwipeEndEvent e, Event::SCallbackInfo& info) {
        try {
            if (swipeRouter.end(core, e.cancelled)) {
                info.cancelled = true;
                lastFrame = {};
                requestFrame();
            }
        } catch (...) {
            swipeRouter.reset();
        }
    }));
}

// Over an opaque fullscreen window Hyprland draws that window and nothing else, so the stage
// the cube is drawn in never comes. This runs on every frame before that choice is used:
// ahead of direct scanout, which returns before any render stage, and outside a render pass,
// so that letting go of the cursor can hand it back to the hardware.
void beforeFrame(const PHLMONITOR& monitor) noexcept {
    const bool open = core.snapshot().phase != prism::Phase::Closed && !sessionLocked();
    holdComposition(open);
    if (!open)
        live.stop();
    else if (monitor)
        monitor->m_solitaryClient.reset(); // chosen again on the next frame: nothing to restore
}

void onRenderStage(const Event::SRenderStageEvent& event) {
    if (event.stage != RENDER_POST_WINDOWS)
        return;
    prism::noteRenderStage();
    if (!event.context) {
        ++missingContext;
        return;
    }
    if (!g_pSessionLockManager || g_pSessionLockManager->isSessionLocked()) {
        ++lockedContext;
        // A locked screen must never show the cube afterwards, nor keep its pictures
        // (they would hold what was on screen when you locked it).
        if (core.snapshot().phase != prism::Phase::Closed)
            resetAll();
        return;
    }

    const auto before = core.snapshot();
    if (before.phase == prism::Phase::Closed) {
        ++closedState;
        live.stop();
        return;
    }

    try {
        const Stopwatch frameTimer;
        const auto now = std::chrono::steady_clock::now();
        if (lastFrame != std::chrono::steady_clock::time_point{} && before.animating) {
            const auto seconds = std::chrono::duration<double>(now - lastFrame).count();
            core.tick(std::clamp(seconds, 0.0, 0.1));
        }
        lastFrame = now;
        const auto state = core.snapshot();
        const auto drag = pointerRouter.dragView();
        renderer.enqueue(event.context->get(), state, core.workspaces(), content.textures(), drag ? &*drag : nullptr);
        if (state.phase == prism::Phase::Closed) {
            live.stop();
        } else if (renderer.quality() == prism::Quality::Full) {
            std::vector<prism::WorkspaceId> shown;
            for (const auto& face : prism::projectFaces(core.workspaces(), state.facePosition, state.openness, state.flatness))
                shown.push_back(face.workspace);
            live.watch(shown);
        }
        if (state.animating && event.monitor && g_pHyprRenderer)
            g_pHyprRenderer->damageMonitor(event.monitor);
        const auto ns = frameTimer.ns();
        ++frameCount;
        frameNsTotal += ns;
        frameNsMax = std::max(frameNsMax, ns);
    } catch (...) {
        core.reset();
    }
}

int prismStatus(lua_State* state) noexcept {
    lua_pushliteral(state, "loaded");
    return 1;
}

int pushResult(lua_State* state, bool result) noexcept {
    lua_pushboolean(state, result);
    return 1;
}

void pushWorkspace(lua_State* state, std::optional<prism::WorkspaceId> workspace) noexcept {
    if (workspace)
        lua_pushinteger(state, *workspace);
    else
        lua_pushnil(state);
}

bool readFiniteNumber(lua_State* state, int index, double& value) noexcept {
    if (lua_type(state, index) != LUA_TNUMBER)
        return false;
    value = lua_tonumber(state, index);
    return std::isfinite(value);
}

int setWorkspaces(lua_State* state) noexcept {
    if (!lua_istable(state, 1) || !lua_checkstack(state, 1))
        return pushResult(state, false);

    const auto count = lua_rawlen(state, 1);
    if (count >= static_cast<std::size_t>(std::numeric_limits<lua_Integer>::max()))
        return pushResult(state, false);

    try {
        std::vector<prism::WorkspaceId> workspaces;
        workspaces.reserve(count);
        for (std::size_t i = 0; i < count; ++i) {
            lua_rawgeti(state, 1, static_cast<lua_Integer>(i + 1));
            if (!lua_isinteger(state, -1)) {
                lua_pop(state, 1);
                return pushResult(state, false);
            }
            workspaces.push_back(lua_tointeger(state, -1));
            lua_pop(state, 1);
        }
        core.setWorkspaces(std::move(workspaces));
        content.retain(core.workspaces());
        requestFrame();
    } catch (...) {
        return pushResult(state, false);
    }
    return pushResult(state, true);
}

int begin(lua_State* state) noexcept {
    if (lua_type(state, 1) != LUA_TSTRING || !lua_isinteger(state, 2))
        return pushResult(state, false);

    std::size_t length;
    const auto* name = lua_tolstring(state, 1, &length);
    const std::string_view directionName{name, length};
    prism::Direction direction;
    if (directionName == "up")
        direction = prism::Direction::Up;
    else if (directionName == "down")
        direction = prism::Direction::Down;
    else if (directionName == "horizontal")
        direction = prism::Direction::Horizontal;
    else
        return pushResult(state, false);

    const auto accepted = core.begin(direction, lua_tointeger(state, 2));
    if (accepted) {
        // Lua callbacks run outside the render pass, which captureWorkspace needs. The
        // workspace the swipe starts on is always re-captured, so the front face is
        // never an old picture of it.
        try {
            const Stopwatch timer;
            renderer.prepareBackdrop();
            content.refresh(core.workspaces(), lua_tointeger(state, 2));
            prepareLabels(lua_tointeger(state, 2));
            noteCapture(timer.ns());
        } catch (...) {
            content.clear();
        }
        requestFrame();
    }
    return pushResult(state, accepted);
}

int open(lua_State* state) noexcept {
    if (!lua_isinteger(state, 1))
        return pushResult(state, false);
    const auto current = lua_tointeger(state, 1);
    const auto accepted = core.open(current);
    if (accepted) {
        try {
            const Stopwatch timer;
            renderer.prepareBackdrop();
            content.refresh(core.workspaces(), current);
            prepareLabels(current);
            noteCapture(timer.ns());
        } catch (...) {
            content.clear();
        }
        requestFrame();
    }
    return pushResult(state, accepted);
}

int close(lua_State* state) noexcept {
    if (!lua_isboolean(state, 1))
        return pushResult(state, false);
    // Escape while dragging a window puts the window back; it does not also close the cube.
    if (pointerRouter.cancelDrag(core)) {
        requestFrame();
        return pushResult(state, true);
    }
    const auto accepted = core.close(lua_toboolean(state, 1) != 0);
    if (accepted)
        requestFrame();
    return pushResult(state, accepted);
}

int rotate(lua_State* state) noexcept {
    if (!lua_isinteger(state, 1))
        return pushResult(state, false);
    const auto delta = lua_tointeger(state, 1);
    if (delta < -8 || delta > 8)
        return pushResult(state, false);
    const auto accepted = core.rotate(static_cast<int>(delta));
    if (accepted)
        requestFrame();
    return pushResult(state, accepted);
}

int update(lua_State* state) noexcept {
    double dx, dy, elapsed;
    if (!readFiniteNumber(state, 1, dx) || !readFiniteNumber(state, 2, dy) ||
        !readFiniteNumber(state, 3, elapsed) || elapsed < 0)
        return pushResult(state, false);

    core.update(dx, dy, elapsed);
    requestFrame();
    return pushResult(state, true);
}

int finish(lua_State* state) noexcept {
    if (!lua_isboolean(state, 1))
        return pushResult(state, false);

    std::optional<double> releaseVelocity;
    if (!lua_isnoneornil(state, 2)) {
        double velocity;
        if (!readFiniteNumber(state, 2, velocity))
            return pushResult(state, false);
        releaseVelocity = velocity;
    }

    core.finish(lua_toboolean(state, 1) != 0, releaseVelocity);
    requestFrame();
    return pushResult(state, true);
}

int tick(lua_State* state) noexcept {
    double elapsed;
    if (!readFiniteNumber(state, 1, elapsed) || elapsed < 0)
        return pushResult(state, false);

    core.tick(elapsed);
    requestFrame();
    return pushResult(state, true);
}

const char* phaseName(prism::Phase phase) noexcept {
    switch (phase) {
        case prism::Phase::Closed:  return "closed";
        case prism::Phase::Opening: return "opening";
        case prism::Phase::Open:    return "open";
        case prism::Phase::Closing: return "closing";
    }
    return "closed";
}

int snapshot(lua_State* state) noexcept {
    const auto current = core.snapshot();
    lua_createtable(state, 0, 10);
    lua_pushstring(state, phaseName(current.phase));
    lua_setfield(state, -2, "phase");
    lua_pushnumber(state, current.openness);
    lua_setfield(state, -2, "openness");
    lua_pushnumber(state, current.facePosition);
    lua_setfield(state, -2, "facePosition");
    lua_pushnumber(state, current.flatness);
    lua_setfield(state, -2, "flatness");
    pushWorkspace(state, current.frontWorkspace);
    lua_setfield(state, -2, "frontWorkspace");
    pushWorkspace(state, current.originWorkspace);
    lua_setfield(state, -2, "originWorkspace");
    lua_pushboolean(state, current.animating);
    lua_setfield(state, -2, "animating");
    pushWorkspace(state, core.targetFront());
    lua_setfield(state, -2, "targetWorkspace");
    pushWorkspace(state, current.selection);
    lua_setfield(state, -2, "selection");
    lua_pushboolean(state, current.held);
    lua_setfield(state, -2, "held");
    return 1;
}

int renderDiagnostics(lua_State* state) noexcept {
    const auto counters = prism::renderDiagnostics();
    lua_createtable(state, 0, 18);
    lua_pushinteger(state, static_cast<lua_Integer>(counters.stage));
    lua_setfield(state, -2, "stage");
    lua_pushinteger(state, static_cast<lua_Integer>(missingContext));
    lua_setfield(state, -2, "missingContext");
    lua_pushinteger(state, static_cast<lua_Integer>(lockedContext));
    lua_setfield(state, -2, "lockedContext");
    lua_pushinteger(state, static_cast<lua_Integer>(closedState));
    lua_setfield(state, -2, "closedState");
    lua_pushinteger(state, static_cast<lua_Integer>(counters.attempted));
    lua_setfield(state, -2, "attempted");
    lua_pushinteger(state, static_cast<lua_Integer>(counters.candidates));
    lua_setfield(state, -2, "candidates");
    lua_pushinteger(state, static_cast<lua_Integer>(counters.ready));
    lua_setfield(state, -2, "ready");
    lua_pushinteger(state, static_cast<lua_Integer>(counters.enqueued));
    lua_setfield(state, -2, "enqueued");
    lua_pushinteger(state, static_cast<lua_Integer>(counters.drawn));
    lua_setfield(state, -2, "drawn");
    const auto stats = content.stats();
    lua_pushinteger(state, static_cast<lua_Integer>(stats.captured));
    lua_setfield(state, -2, "captured");
    lua_pushinteger(state, static_cast<lua_Integer>(stats.failed));
    lua_setfield(state, -2, "captureFailed");
    lua_pushinteger(state, static_cast<lua_Integer>(stats.reused));
    lua_setfield(state, -2, "reused");
    lua_pushinteger(state, static_cast<lua_Integer>(frameCount));
    lua_setfield(state, -2, "frames");
    lua_pushinteger(state, static_cast<lua_Integer>(frameCount ? frameNsTotal / frameCount : 0));
    lua_setfield(state, -2, "frameNsMean");
    lua_pushinteger(state, static_cast<lua_Integer>(frameNsMax));
    lua_setfield(state, -2, "frameNsMax");
    lua_pushinteger(state, static_cast<lua_Integer>(captureNsLast));
    lua_setfield(state, -2, "captureNsLast");
    lua_pushinteger(state, static_cast<lua_Integer>(captureNsMax));
    lua_setfield(state, -2, "captureNsMax");
    // Swipes the plugin took over while the cube was open: 0 after you swiped means the
    // events never reached it.
    lua_pushinteger(state, static_cast<lua_Integer>(swipesOwned));
    lua_setfield(state, -2, "swipesOwned");
    lua_pushinteger(state, static_cast<lua_Integer>(clicksOwned));
    lua_setfield(state, -2, "clicksOwned");
    lua_pushboolean(state, renderer.hasBackdrop());
    lua_setfield(state, -2, "backdrop");
    lua_pushstring(state, renderer.quality() == prism::Quality::Full ? "full" : "lite");
    lua_setfield(state, -2, "quality");
    lua_pushinteger(state, static_cast<lua_Integer>(liveRedraws));
    lua_setfield(state, -2, "liveRedraws");
    lua_pushinteger(state, static_cast<lua_Integer>(liveRedrawNsLast));
    lua_setfield(state, -2, "liveRedrawNsLast");
    lua_pushinteger(state, static_cast<lua_Integer>(liveRedrawNsMax));
    lua_setfield(state, -2, "liveRedrawNsMax");
    lua_pushinteger(state, static_cast<lua_Integer>(live.awake()));
    lua_setfield(state, -2, "liveWindows");
    lua_pushboolean(state, !composed.empty());
    lua_setfield(state, -2, "composing");
    return 1;
}

int setQuality(lua_State* state) noexcept {
    if (lua_type(state, 1) != LUA_TSTRING)
        return pushResult(state, false);
    const std::string_view name{lua_tostring(state, 1)};
    if (name == "full")
        applyQuality(prism::Quality::Full);
    else if (name == "lite")
        applyQuality(prism::Quality::Lite);
    else
        return pushResult(state, false);
    return pushResult(state, true);
}

// The same routers the mouse listeners use, callable from Lua: the nested test cannot make
// the compositor deliver a pointer event, so it drives the click logic through these. They
// do NOT go through Hyprland's event path (that is only proven by a live click).
int pointerClick(lua_State* state) noexcept {
    double x, y;
    if (!readFiniteNumber(state, 1, x) || !readFiniteNumber(state, 2, y))
        return pushResult(state, false);
    try {
        const bool pressed = pointerRouter.press(core, x, y);
        const bool released = pointerRouter.release(core, x, y);
        requestFrame();
        return pushResult(state, pressed && released);
    } catch (...) {
        return pushResult(state, false);
    }
}

int pointerScroll(lua_State* state) noexcept {
    double delta;
    if (!readFiniteNumber(state, 1, delta))
        return pushResult(state, false);
    try {
        static std::uint32_t fakeClock = 100000;
        fakeClock += 1000;
        const bool owned = pointerRouter.scroll(core, delta, lua_toboolean(state, 2) != 0, fakeClock);
        requestFrame();
        return pushResult(state, owned);
    } catch (...) {
        return pushResult(state, false);
    }
}

// The window dropped on a workspace, once: { window = "0x...", workspace = N }, or nil. Lua moves
// it (hl.dsp.window.move), so the compositor's own dispatcher does the work.
int takeDrop(lua_State* state) noexcept {
    if (!pendingDrop) {
        lua_pushnil(state);
        return 1;
    }
    const auto drop = *pendingDrop;
    pendingDrop.reset();
    lua_createtable(state, 0, 2);
    char address[32];
    std::snprintf(address, sizeof address, "0x%llx", static_cast<unsigned long long>(drop.window));
    lua_pushstring(state, address);
    lua_setfield(state, -2, "window");
    lua_pushinteger(state, static_cast<lua_Integer>(drop.workspace));
    lua_setfield(state, -2, "workspace");
    return 1;
}

// The workspace dropped on another, once: { from = N, to = M }, or nil. Lua renumbers.
int takeReorder(lua_State* state) noexcept {
    if (!pendingReorder) {
        lua_pushnil(state);
        return 1;
    }
    const auto reorder = *pendingReorder;
    pendingReorder.reset();
    lua_createtable(state, 0, 2);
    lua_pushinteger(state, static_cast<lua_Integer>(reorder.from));
    lua_setfield(state, -2, "from");
    lua_pushinteger(state, static_cast<lua_Integer>(reorder.to));
    lua_setfield(state, -2, "to");
    return 1;
}

// After Lua renumbered the workspaces: remap({ {old, new}, ... }, front). The pictures and
// labels are keyed by number, so all are taken again; the cube turns to `front`.
int remap(lua_State* state) noexcept {
    if (!lua_istable(state, 1) || !lua_checkstack(state, 2))
        return pushResult(state, false);
    try {
        std::vector<std::pair<prism::WorkspaceId, prism::WorkspaceId>> moves;
        const auto count = lua_rawlen(state, 1);
        if (count > 64)
            return pushResult(state, false);
        for (std::size_t i = 0; i < count; ++i) {
            lua_rawgeti(state, 1, static_cast<lua_Integer>(i + 1));
            if (!lua_istable(state, -1)) {
                lua_pop(state, 1);
                return pushResult(state, false);
            }
            lua_rawgeti(state, -1, 1);
            lua_rawgeti(state, -2, 2);
            const bool valid = lua_isinteger(state, -2) && lua_isinteger(state, -1);
            if (valid)
                moves.emplace_back(lua_tointeger(state, -2), lua_tointeger(state, -1));
            lua_pop(state, 3);
            if (!valid)
                return pushResult(state, false);
        }
        core.remap(moves);
        content.clear();
        const auto snapshot = core.snapshot();
        if (snapshot.phase != prism::Phase::Closed) {
            content.refresh(core.workspaces(), std::nullopt);
            if (snapshot.originWorkspace)
                prepareLabels(*snapshot.originWorkspace);
        }
        if (lua_isinteger(state, 2))
            core.rotateTo(lua_tointeger(state, 2));
        requestFrame();
        return pushResult(state, true);
    } catch (...) {
        content.clear();
        return pushResult(state, false);
    }
}

// Re-captures what changed while the cube is open (after a window was moved).
int refresh(lua_State* state) noexcept {
    try {
        const auto snapshot = core.snapshot();
        if (snapshot.phase == prism::Phase::Closed)
            return pushResult(state, false);
        const Stopwatch timer;
        content.refresh(core.workspaces(), std::nullopt);
        noteCapture(timer.ns());
        if (snapshot.originWorkspace)
            prepareLabels(*snapshot.originWorkspace);
        requestFrame();
        return pushResult(state, true);
    } catch (...) {
        content.clear();
        return pushResult(state, false);
    }
}

// Test hook: where a point (u, v; the centre unless given) of workspace N's face is right now
// (output fractions), or nil when it is not on screen. Lets the nested test aim a drop at a workspace without redoing the projection.
int faceCentre(lua_State* state) noexcept {
    if (!lua_isinteger(state, 1)) {
        lua_pushnil(state);
        return 1;
    }
    const auto id = lua_tointeger(state, 1);
    double u = 0.5, v = 0.5;
    readFiniteNumber(state, 2, u);
    readFiniteNumber(state, 3, v);
    const auto snapshot = core.snapshot();
    for (const auto& face : prism::projectFaces(core.workspaces(), snapshot.facePosition, snapshot.openness, snapshot.flatness)) {
        if (face.workspace == id) {
            const auto p = face.point(u, v);
            lua_createtable(state, 0, 2);
            lua_pushnumber(state, p.x);
            lua_setfield(state, -2, "x");
            lua_pushnumber(state, p.y);
            lua_setfield(state, -2, "y");
            return 1;
        }
    }
    lua_pushnil(state);
    return 1;
}

// Test hooks, like pointerClick: the three halves of a drag.
int pointerPress(lua_State* state) noexcept {
    double x, y;
    if (!readFiniteNumber(state, 1, x) || !readFiniteNumber(state, 2, y))
        return pushResult(state, false);
    return pushResult(state, pointerRouter.press(core, x, y));
}

int pointerMove(lua_State* state) noexcept {
    double x, y;
    if (!readFiniteNumber(state, 1, x) || !readFiniteNumber(state, 2, y))
        return pushResult(state, false);
    const bool dragging = pointerRouter.move(core, x, y);
    requestFrame();
    return pushResult(state, dragging);
}

int pointerRelease(lua_State* state) noexcept {
    double x, y;
    if (!readFiniteNumber(state, 1, x) || !readFiniteNumber(state, 2, y))
        return pushResult(state, false);
    const bool owned = pointerRouter.release(core, x, y);
    if (const auto drop = pointerRouter.takeDrop())
        pendingDrop = drop;
    if (const auto reorder = pointerRouter.takeReorder())
        pendingReorder = reorder;
    requestFrame();
    return pushResult(state, owned);
}

int reset(lua_State* state) noexcept {
    core.reset();
    live.stop();
    holdComposition(false);
    swipeRouter.reset();
    pointerRouter.reset();
    swallowedButtons.clear();
    pendingDrop.reset();
    pendingReorder.reset();
    lastFrame = {};
    requestFrame();
    return pushResult(state, true);
}

int takeSelection(lua_State* state) noexcept {
    pushWorkspace(state, core.takeSelection());
    return 1;
}

// Draws the faces whose windows drew something. Queued by LiveFaces, so it runs outside a render.
void redrawFaces(std::span<const prism::WorkspaceId> workspaces) noexcept {
    try {
        if (core.snapshot().phase == prism::Phase::Closed || sessionLocked())
            return;
        const Stopwatch timer;
        content.redraw(workspaces);
        liveRedrawNsLast = timer.ns();
        liveRedrawNsMax = std::max(liveRedrawNsMax, liveRedrawNsLast);
        ++liveRedraws;
        requestFrame();
    } catch (...) {
        content.clear();
    }
}

// Ends a running workspace switch animation at once: the switch Lua makes underneath the cube
// must be complete when the cube gets out of the way.
int warpWorkspaces(lua_State* state) noexcept {
    try {
        if (!State::workspaceState())
            return pushResult(state, false);
        for (const auto& ref : State::workspaceState()->workspaceRefs()) {
            const auto workspace = ref.lock();
            if (!workspace)
                continue;
            if (workspace->m_alpha)
                workspace->m_alpha->warp();
            if (workspace->m_renderOffset)
                workspace->m_renderOffset->warp();
        }
        requestFrame();
        return pushResult(state, true);
    } catch (...) {
        return pushResult(state, false);
    }
}

struct LuaBinding {
    const char* name;
    PLUGIN_LUA_FN callback;
};

constexpr std::array luaBindings{
    LuaBinding{"prismStatus", prismStatus},
    LuaBinding{"setWorkspaces", setWorkspaces},
    LuaBinding{"begin", begin},
    LuaBinding{"open", open},
    LuaBinding{"close", close},
    LuaBinding{"rotate", rotate},
    LuaBinding{"update", update},
    LuaBinding{"finish", finish},
    LuaBinding{"tick", tick},
    LuaBinding{"snapshot", snapshot},
    LuaBinding{"renderDiagnostics", renderDiagnostics},
    LuaBinding{"setQuality", setQuality},
    LuaBinding{"pointerClick", pointerClick},
    LuaBinding{"pointerPress", pointerPress},
    LuaBinding{"pointerMove", pointerMove},
    LuaBinding{"pointerRelease", pointerRelease},
    LuaBinding{"takeDrop", takeDrop},
    LuaBinding{"takeReorder", takeReorder},
    LuaBinding{"remap", remap},
    LuaBinding{"faceCentre", faceCentre},
    LuaBinding{"refresh", refresh},
    LuaBinding{"pointerScroll", pointerScroll},
    LuaBinding{"reset", reset},
    LuaBinding{"takeSelection", takeSelection},
    LuaBinding{"warpWorkspaces", warpWorkspaces},
};

void unregisterBindings(HANDLE handle, std::size_t registered) noexcept {
    while (registered > 0) {
        const auto& binding = luaBindings[--registered];
        try {
            HyprlandAPI::removeLuaFunction(handle, PRISM_NAMESPACE, binding.name);
        } catch (...) {
            // Hyprland also removes callbacks registered to this handle on unload.
        }
    }
}

} // namespace

APICALL EXPORT std::string PLUGIN_API_VERSION() {
    return HYPRLAND_API_VERSION;
}

APICALL EXPORT PLUGIN_DESCRIPTION_INFO PLUGIN_INIT(HANDLE handle) {
    if (std::string_view{__hyprland_api_get_hash()} != BUILD_ABI.data()) {
        throw std::runtime_error("Prism ABI mismatch. Rebuild against the running Hyprland version.");
    }

    PLUGIN_DESCRIPTION_INFO description{
        "Prism",
        "Workspace overview",
        "MyArch contributors",
        "3.0.0",
    };

    std::size_t registered = 0;
    try {
        for (const auto& binding : luaBindings) {
            if (!HyprlandAPI::addLuaFunction(handle, PRISM_NAMESPACE, binding.name, binding.callback))
                throw std::runtime_error(std::string{"Prism could not register Lua function "} + binding.name);
            ++registered;
        }
    } catch (...) {
        unregisterBindings(handle, registered);
        throw;
    }

    pluginHandle = handle;
    try {
        renderListener = Event::bus()->m_events.render.stage.listen(onRenderStage);
        preCheckListener = Event::bus()->m_events.render.preChecks.listen(beforeFrame);
        installInvalidators();
        installSwipe();
        installPointer();
        applyQuality(prism::Quality::Full);
    } catch (...) {
        renderListener.reset();
        preCheckListener.reset();
        invalidators.clear();
        swipeListeners.clear();
        pointerListeners.clear();
        unregisterBindings(handle, luaBindings.size());
        pluginHandle = nullptr;
        throw;
    }
    return description;
}

APICALL EXPORT void PLUGIN_EXIT() {
    renderListener.reset();
    preCheckListener.reset();
    live.stop();
    holdComposition(false);
    invalidators.clear();
    swipeListeners.clear();
    pointerListeners.clear();
    swipeRouter.reset();
    pointerRouter.reset();
    swallowedButtons.clear();
    content.clear();
    renderer.reset();
    if (pluginHandle) {
        unregisterBindings(pluginHandle, luaBindings.size());
        pluginHandle = nullptr;
    }
    core = {};
}
