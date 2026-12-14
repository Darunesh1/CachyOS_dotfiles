#pragma once

#include <cstdint>
#include <optional>
#include <utility>
#include <vector>

namespace prism {

using WorkspaceId = std::int64_t;

enum class Direction { Up, Down, Horizontal };
enum class Phase { Closed, Opening, Open, Closing };

struct Snapshot {
    Phase phase;
    double openness;
    double facePosition;
    double flatness; // 0: the cube, 1: a flat row of every workspace (used while dragging a window)
    std::optional<WorkspaceId> frontWorkspace;
    std::optional<WorkspaceId> originWorkspace;
    bool animating;
    std::optional<WorkspaceId> virtualWorkspace; // the "+ New workspace" face: it does not exist yet
};

class Core {
public:
    // `virtualId` adds one last face for a workspace that does not exist yet ("+ New
    // workspace"). Ignored when that id is already in the list.
    void setWorkspaces(std::vector<WorkspaceId> workspaces, std::optional<WorkspaceId> virtualId = std::nullopt);
    [[nodiscard]] std::optional<WorkspaceId> virtualWorkspace() const { return virtual_; }
    [[nodiscard]] const std::vector<WorkspaceId>& workspaces() const;

    // Deltas are in gesture units, with right and down positive. Release velocity
    // uses the same sign, in units per second along the gesture's axis.
    bool begin(Direction direction, WorkspaceId current);
    void update(double dx, double dy, double dtSeconds);
    void finish(bool cancelled, std::optional<double> releaseVelocity = std::nullopt);

    bool open(WorkspaceId current);
    bool close(bool selectFront);
    bool rotate(int faceDelta);
    // Turn the cube so that `workspace` is the front face, by the shortest way round.
    // False when the cube is not open or the workspace is not a face.
    bool rotateTo(WorkspaceId workspace);
    // Unfold the cube into a flat row so every workspace is a drop target, or fold it back.
    // Only does anything while the cube is open.
    void setFlat(bool flat);
    void reset();
    // Workspaces were renumbered ({old, new} pairs, the set of ids unchanged): carry the state
    // that names one to its new number.
    void remap(const std::vector<std::pair<WorkspaceId, WorkspaceId>>& oldToNew);

    void tick(double dtSeconds);
    [[nodiscard]] Snapshot snapshot() const;
    // The face the cube is turning TO (what Enter would choose), not the one in front this
    // frame. A click during a turn must compare against this.
    [[nodiscard]] std::optional<WorkspaceId> targetFront() const;
    // A committed close delivers its workspace once, after the animation ends.
    [[nodiscard]] std::optional<WorkspaceId> takeSelection();

private:
    struct Gesture {
        Direction direction;
        bool returnOpen;
        double startFacePosition;
        double returnFacePosition;
        std::optional<WorkspaceId> returnSelection;
        double distance = 0;
        double velocity = 0;
    };

    [[nodiscard]] Phase phase() const;
    bool startFromWorkspace(WorkspaceId current);
    void settle(bool open, std::optional<WorkspaceId> selection, double velocity);
    void completeClose();

    std::vector<WorkspaceId> workspaces_; // includes virtual_, last
    std::optional<WorkspaceId> virtual_;
    std::optional<Gesture> gesture_;
    std::optional<WorkspaceId> originWorkspace_;
    std::optional<WorkspaceId> pendingSelection_;
    std::optional<WorkspaceId> selection_;
    bool targetOpen_ = false;
    double openness_ = 0;
    double opennessVelocity_ = 0;
    double facePosition_ = 0;
    double targetFacePosition_ = 0;
    double faceVelocity_ = 0;
    bool targetFlat_ = false;
    double flatness_ = 0;
    double flatVelocity_ = 0;
};

} // namespace prism
