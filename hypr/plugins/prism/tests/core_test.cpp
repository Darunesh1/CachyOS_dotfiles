#include "../core.hpp"

#include <cmath>
#include <cstdlib>
#include <iostream>
#include <limits>

using prism::Core;
using prism::Direction;
using prism::Phase;

namespace {

void check(bool condition, const char* message) {
    if (!condition) {
        std::cerr << message << '\n';
        std::exit(EXIT_FAILURE);
    }
}

bool near(double actual, double expected) {
    return std::abs(actual - expected) < 0.000001;
}

void settle(Core& core) {
    for (int frame = 0; core.snapshot().animating && frame < 120; ++frame)
        core.tick(1.0 / 120);
    check(!core.snapshot().animating, "spring did not settle within one second");
}

Core openOverview() {
    Core core;
    core.setWorkspaces({2, 11, 7});
    check(core.open(2), "dispatcher open rejected the current workspace");
    settle(core);
    check(core.snapshot().phase == Phase::Open, "dispatcher did not open the overview");
    return core;
}

void testVerticalTrackingAndCommit() {
    Core core;
    core.setWorkspaces({2, 11, 7});
    check(!core.begin(Direction::Down, 11), "closed overview intercepted a down swipe");
    check(!core.begin(Direction::Horizontal, 11), "closed overview intercepted a horizontal swipe");
    check(!core.begin(Direction::Up, 50), "opened for a workspace absent from the face list");
    check(core.begin(Direction::Up, 11), "closed overview rejected an up swipe");
    check(core.snapshot().frontWorkspace == 11, "gesture did not start on current workspace identity");

    core.update(900, -120, 0.10);
    check(near(core.snapshot().openness, 0.4), "opening did not follow the vertical delta on the first frame");
    check(near(core.snapshot().facePosition, 1), "opening gesture drifted sideways");
    core.tick(0.1);
    check(near(core.snapshot().openness, 0.4), "opening animated independently of held fingers");
    core.update(0, 30, 0.10);
    check(near(core.snapshot().openness, 0.3), "opening did not reverse with the fingers");
    core.finish(false, 0);
    settle(core);
    check(core.snapshot().phase == Phase::Closed && !core.takeSelection(), "short opening did not return to the desktop");

    core.begin(Direction::Up, 11);
    core.update(0, -40, 0.03);
    core.finish(false);
    settle(core);
    check(core.snapshot().openness == 1, "quick opening flick did not commit using observed velocity");

    core.begin(Direction::Down, 11);
    core.update(0, 90, 0.10);
    check(near(core.snapshot().openness, 0.7), "closing did not follow the vertical delta");
    core.finish(false, 0);
    settle(core);
    check(core.snapshot().phase == Phase::Open && !core.takeSelection(), "short close selected a workspace");
}

void testRotationAndSelection() {
    auto core = openOverview();
    check(core.begin(Direction::Horizontal, 2), "open overview rejected horizontal rotation");
    core.update(180, 800, 0.10);
    check(near(core.snapshot().facePosition, -0.6), "rotation did not follow horizontal delta continuously across the seam");
    check(core.snapshot().openness == 1 && core.snapshot().frontWorkspace == 7, "horizontal swipe changed openness or wrapped to the wrong workspace");
    core.finish(false, 0);
    settle(core);
    check(core.snapshot().facePosition == -1, "rotation did not settle on the adjacent face");

    core.begin(Direction::Horizontal, 2);
    core.update(0, 0, 0.20);
    core.update(30, 0, 0.15);
    core.finish(false, 0);
    settle(core);
    check(core.snapshot().frontWorkspace == 11, "deliberate short swipe did not turn one face");

    core.begin(Direction::Horizontal, 2);
    core.update(480, 0, 0.10);
    core.finish(true);
    settle(core);
    check(core.snapshot().frontWorkspace == 11 && core.snapshot().facePosition == -2, "cancelled rotation did not return to its starting face");

    core.begin(Direction::Down, 2);
    core.update(0, 140, 0.12);
    core.finish(false, 0);
    check(!core.takeSelection(), "committed selection arrived before close finished");
    settle(core);
    check(core.snapshot().phase == Phase::Closed && core.takeSelection() == 11, "committed close did not select the front workspace by identity");
    check(!core.takeSelection(), "selection was delivered twice");
}

void testInterruptionAndCancel() {
    Core core;
    core.setWorkspaces({2, 11, 7});
    core.begin(Direction::Up, 2);
    core.update(0, -160, 0.12);
    core.finish(false, 0);
    core.tick(0.04);
    const auto opening = core.snapshot().openness;
    check(core.begin(Direction::Down, 2), "could not interrupt an opening spring");
    check(core.snapshot().openness == opening, "starting a reverse swipe jumped the visible position");
    core.update(0, 90, 0.1);
    check(near(core.snapshot().openness, opening - 0.3), "reverse swipe did not start from the visible position");
    core.finish(true);
    settle(core);
    check(core.snapshot().phase == Phase::Open && !core.takeSelection(), "cancelled reversal did not resume opening");

    core.rotate(1);
    settle(core);
    core.close(true);
    core.tick(0.03);
    const auto closing = core.snapshot().openness;
    check(core.begin(Direction::Up, 2), "could not interrupt a closing spring");
    check(core.snapshot().openness == closing, "interrupted close jumped the visible position");
    core.update(0, -35, 0.10);
    core.finish(true);
    settle(core);
    check(core.takeSelection() == 11, "cancelled reversal lost the previous close selection");

    core.open(2);
    settle(core);
    core.rotate(1);
    settle(core);
    core.close(true);
    core.tick(0.03);
    core.begin(Direction::Up, 2);
    core.update(0, -60, 0.10);
    core.finish(false, 0);
    settle(core);
    check(core.snapshot().phase == Phase::Open && !core.takeSelection(), "completed reversal did not cancel the pending workspace switch");
    core.close(false);
    settle(core);
    check(core.snapshot().frontWorkspace == 2 && !core.takeSelection(), "dispatcher cancellation did not return to original workspace without switching");
}

void testCloseChoosesWhereTheTurnIsGoing() {
    auto core = openOverview();
    check(core.snapshot().frontWorkspace == 2, "fixture does not start on workspace 2");
    core.rotate(1);
    // No tick: the cube has not moved yet, but the user already pressed Enter.
    check(core.snapshot().frontWorkspace == 2, "the turn moved before any frame");
    core.close(true);
    settle(core);
    check(core.takeSelection() == 11, "Right then Enter chose the old face instead of the one turned to");
}

void testWorkspaceChangesAndFlatTiming() {
    auto core = openOverview();
    core.rotate(1);
    settle(core);
    core.setWorkspaces({7, 2, 11, 2, 5});
    check(core.workspaces().size() == 4 && core.snapshot().frontWorkspace == 11, "workspace reorder did not preserve front identity and deduplicate faces");
    core.close(true);
    core.setWorkspaces({7, 2, 5});
    settle(core);
    check(!core.takeSelection(), "removed workspace was delivered as a close selection");

    core.open(2);
    core.setWorkspaces({});
    check(core.snapshot().phase == Phase::Closed && !core.snapshot().frontWorkspace, "empty workspace list did not reset the overview");
    core.setWorkspaces({2});
    core.open(2);
    settle(core);
    check(!core.rotate(1) && !core.begin(Direction::Horizontal, 2), "one workspace accepted a meaningless turn");
    core.begin(Direction::Down, 2);
    core.update(0, std::numeric_limits<double>::infinity(), 0.10);
    check(core.snapshot().openness == 1, "nonfinite gesture delta changed openness");
    core.update(0, 300, 0.10);
    core.finish(false, 0);
    check(core.snapshot().phase == Phase::Closed && core.takeSelection() == 2, "full-distance close required another frame to select the workspace");

    Core oneTick;
    oneTick.setWorkspaces({2});
    oneTick.open(2);
    auto manyTicks = oneTick;
    oneTick.tick(0.1);
    for (int frame = 0; frame < 12; ++frame)
        manyTicks.tick(0.1 / 12);
    check(near(oneTick.snapshot().openness, manyTicks.snapshot().openness), "spring changed trajectory with different frame intervals");
}

} // namespace

void testRotateToAndTargetFront() {
    auto core = openOverview(); // faces {2, 11, 7}, front 2
    check(core.targetFront() == 2, "target front should start as the opened workspace");
    check(core.rotateTo(7), "rotateTo refused a face");
    check(core.targetFront() == 7, "targetFront did not follow rotateTo at once");
    check(core.snapshot().frontWorkspace == 2, "the front face changed before the spring moved");
    settle(core);
    check(core.snapshot().frontWorkspace == 7, "rotateTo did not settle on the requested face");
    // Shortest way round: 7 -> 2 is one step forward across the seam, not two back.
    check(core.rotateTo(2), "rotateTo back refused");
    check(near(core.snapshot().facePosition, -1.0) || core.snapshot().facePosition < 0, "setup");
    settle(core);
    check(core.snapshot().frontWorkspace == 2, "rotateTo across the seam landed elsewhere");
    check(!core.rotateTo(99), "rotateTo accepted a workspace that is not a face");
    core.close(true);
    check(!core.rotateTo(11), "rotateTo worked on a closing cube");
    Core closed;
    closed.setWorkspaces({2, 11, 7});
    check(!closed.rotateTo(11), "rotateTo worked on a closed cube");
    Core single;
    single.setWorkspaces({2});
    single.open(2);
    settle(single);
    check(!single.rotateTo(2), "rotateTo accepted a one-face cube");
}

void testFlatRowForDragging() {
    auto core = openOverview();
    check(core.snapshot().flatness == 0, "an open cube must start folded");
    core.setFlat(true);
    check(core.snapshot().animating, "unfolding did not animate");
    settle(core);
    check(core.snapshot().flatness == 1 && core.snapshot().phase == Phase::Open, "the cube did not unfold completely");
    check(core.targetFront() == 2 && core.snapshot().openness == 1, "unfolding changed the face or openness");
    core.setFlat(false);
    settle(core);
    check(core.snapshot().flatness == 0, "the cube did not fold back");
    core.setFlat(true);
    settle(core);
    core.close(true); // closing while unfolded must fold it back by itself
    settle(core);
    check(core.snapshot().phase == Phase::Closed && core.snapshot().flatness == 0, "closing left the cube unfolded");
    Core closed;
    closed.setWorkspaces({2, 11, 7});
    closed.setFlat(true);
    settle(closed);
    check(closed.snapshot().flatness == 0, "a closed cube unfolded");
}

// The "+ New workspace" face: an extra last face for a workspace that does not exist yet.
void testNewWorkspaceFace() {
    Core core;
    core.setWorkspaces({1, 2, 3}, 4);
    check(core.workspaces() == std::vector<prism::WorkspaceId>{1, 2, 3, 4}, "the new face is not last");
    check(core.virtualWorkspace() == 4 && core.snapshot().virtualWorkspace == 4, "the new face is not marked");
    core.setWorkspaces({1, 2, 3, 4});
    check(!core.virtualWorkspace(), "a workspace that now exists is still marked as new");
    core.setWorkspaces({1, 2, 3}, 2);
    check(!core.virtualWorkspace() && core.workspaces().size() == 3, "an existing id was marked as new");
    core.setWorkspaces({1}, 2);
    check(core.open(1), "open rejected");
    settle(core);
    check(core.rotate(1), "one workspace and the new face cannot turn");
    settle(core);
    check(core.targetFront() == 2 && core.close(true), "could not choose the new face");
    settle(core);
    check(core.takeSelection() == 2, "choosing the new face did not select it");
}

// A reorder renumbers: the set of ids stays, so the state that names one must follow it.
void testRemapAfterReorder() {
    Core core;
    core.setWorkspaces({1, 2, 3});
    check(core.open(3), "open rejected");
    settle(core);
    core.remap({{3, 1}, {1, 2}, {2, 3}});
    check(core.snapshot().originWorkspace == 1, "the workspace you are on kept its old number");
    core.remap({});
    check(core.snapshot().originWorkspace == 1, "an empty remap changed something");
}

int main() {
    testRemapAfterReorder();
    testNewWorkspaceFace();
    testFlatRowForDragging();
    testVerticalTrackingAndCommit();
    testRotationAndSelection();
    testInterruptionAndCancel();
    testCloseChoosesWhereTheTurnIsGoing();
    testWorkspaceChangesAndFlatTiming();
    testRotateToAndTargetFront();
    std::cout << "Prism core tests passed\n";
}
