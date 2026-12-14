#include "../render.hpp"

#include <cstdlib>
#include <iostream>
#include <limits>

namespace {

void check(bool condition, const char* what) {
    if (!condition) {
        std::cerr << what << '\n';
        std::exit(EXIT_FAILURE);
    }
}

bool near(double a, double b) {
    return std::abs(a - b) < 1e-8;
}

void checkSameFrame(std::span<const prism::ProjectedFace> a, std::span<const prism::ProjectedFace> b) {
    check(a.size() == b.size(), "rotation changed the number of visible faces");
    for (const auto& face : a) {
        const auto i = std::ranges::find(b, face.workspace, &prism::ProjectedFace::workspace);
        check(i != b.end(), "wrapped rotation lost a workspace");
        const auto left = face.point(0, 0);
        const auto right = face.point(1, 1);
        check(near(i->point(0, 0).x, left.x) && near(i->point(0, 0).y, left.y) &&
              near(i->point(1, 1).x, right.x) && near(i->point(1, 1).y, right.y),
              "wrapped rotation moved a corner");
    }
}

} // namespace

int main() {
    using prism::projectFaces;
    const std::vector<prism::WorkspaceId> ids{9, 2, 16, 8, 4, 7};
    // Near closed the cube fades over the real screen, when both show the same workspace.
    using prism::handOver;
    check(near(handOver(0, true), 0) && near(handOver(0.075, true), 0.5), "no fade at the ends");
    check(near(handOver(0.15, true), 1) && near(handOver(1, true), 1), "the open cube is see-through");
    check(near(handOver(0.05, false), 1), "faded over a different workspace");
    check(near(handOver(std::numeric_limits<double>::quiet_NaN(), true), 1), "a bad openness hid the cube");

    check(projectFaces({}, 0, 1).empty(), "empty workspace collection drew a face");
    check(projectFaces(ids, std::numeric_limits<double>::infinity(), 1).empty(), "invalid angle was rendered");

    auto flat = projectFaces(ids, 1, 0);
    check(flat.size() == 1 && flat[0].workspace == 2, "closed frame lost active workspace identity");
    check(near(flat[0].point(0, 0).x, 0) && near(flat[0].point(1, 1).y, 1),
          "closed workspace did not fill the output");
    auto open = projectFaces(ids, 1, 1);
    check(open.size() == 3 && open.back().workspace == 2, "back faces or draw order are incorrect");
    // Six workspaces: the smallest adaptive size, 58 % of the output, centred.
    check(near(open.back().point(0, 0).x, 0.21) && near(open.back().point(1, 1).y, 0.79),
          "open front face does not have the requested aspect and scale");
    const auto& next = *std::ranges::find(open, 16, &prism::ProjectedFace::workspace);
    check(next.point(0, 0).y < next.point(1, 0).y, "both edges of an angled face have the same perspective");
    check(next.point(0, 0).x > open.back().point(1, 0).x, "neighbor crossed the front hinge");
    checkSameFrame(projectFaces(ids, 0.3, 1), projectFaces(ids, -5.7, 1));
    checkSameFrame(projectFaces(ids, 0.3, 1), projectFaces(ids, 12.3, 1));

    for (std::size_t n = 1; n <= ids.size(); ++n) {
        const auto subset = std::span(ids).first(n);
        for (int tick = -100; tick <= 100; ++tick) {
            const double position = n == 1 ? 0 : tick / 13.0;
            const auto frame = projectFaces(subset, position, 1);
            check(!frame.empty(), "overview turned edge-on and disappeared");
            for (const auto& f : frame) {
                const auto l = f.point(0, 0);
                const auto r = f.point(1, 1);
                check(l.x < r.x && l.y < r.y && std::isfinite(l.y) && std::isfinite(r.y),
                      "degenerate projected face");
            }
        }
    }
    // Adaptive size: fewer workspaces, bigger front face; always centred, inside the
    // output with room at the sides, and the two neighbours stay visible.
    double previous = 1;
    for (std::size_t n = 1; n <= 8; ++n) {
        std::vector<prism::WorkspaceId> many(n);
        for (std::size_t i = 0; i < n; ++i)
            many[i] = static_cast<prism::WorkspaceId>(i + 1);
        const auto fraction = prism::openFaceFraction(n);
        check(fraction <= previous + 1e-12 && fraction >= 0.58 - 1e-12 && fraction <= 0.72 + 1e-12,
              "face size is not monotone or left its bounds");
        previous = fraction;
        const auto frame = projectFaces(many, 0, 1);
        const auto& front = *std::ranges::find(frame, 1, &prism::ProjectedFace::workspace);
        const auto l = front.point(0, 0);
        const auto r = front.point(1, 1);
        check(near(r.x - l.x, fraction) && near(r.y - l.y, fraction), "front face is not the adaptive size");
        check(near(l.x + r.x, 1) && near(l.y + r.y, 1), "front face is not centred");
        check(l.x >= 0.1 && r.x <= 0.9, "front face leaves no room for its neighbours");
        // With 3 or 4 faces the neighbours are edge-on or facing away (a cube's sides),
        // as before this change; from 5 faces the two neighbours show beside the front.
        if (n >= 5)
            check(frame.size() == 3, "a neighbour face disappeared at the adaptive size");
    }
    check(prism::openFaceFraction(2) > prism::openFaceFraction(6), "fewer workspaces must give bigger faces");

    // The flat row (used while dragging a window): every workspace is visible, in order, inside
    // the screen, without overlapping, whatever the count. Eight workspaces is the largest case.
    for (std::size_t n = 1; n <= 8; ++n) {
        std::vector<prism::WorkspaceId> many(n);
        for (std::size_t i = 0; i < n; ++i)
            many[i] = static_cast<prism::WorkspaceId>(i + 1);
        const double middle = n > 1 ? static_cast<double>(n - 1) / 2 : 0.0; // centre the row on its middle
        auto row = projectFaces(many, middle, 1, 1);
        check(row.size() == n, "the flat row must show every workspace exactly once");
        std::ranges::sort(row, {}, [](const prism::ProjectedFace& f) { return f.point(0, 0).x; });
        for (std::size_t i = 0; i < row.size(); ++i) {
            const auto l = row[i].point(0, 0), r = row[i].point(1, 1);
            check(l.x >= 0.0 && r.x <= 1.0, "a face of the flat row leaves the screen");
            if (i > 0)
                check(row[i - 1].point(1, 0).x <= l.x + 1e-9, "faces of the flat row overlap");
        }
        // In number order, left to right and centred, whichever face was in front: a
        // workspace is reordered by dropping it on a position in this row.
        for (const double position : {0.0, 1.0, 2.5, -3.0, 9.0}) {
            const auto any = projectFaces(many, position, 1, 1);
            double previousX = -1, leftEdge = 1, rightEdge = 0;
            for (const auto id : many) {
                const auto face = std::ranges::find(any, id, &prism::ProjectedFace::workspace);
                check(face != any.end(), "the flat row lost a workspace");
                const double x = face->point(0.5, 0.5).x;
                check(x > previousX, "the flat row is not in number order");
                previousX = x;
                leftEdge = std::min(leftEdge, face->point(0, 0).x);
                rightEdge = std::max(rightEdge, face->point(1, 0).x);
            }
            check(near(leftEdge, 1 - rightEdge), "the flat row is not centred");
        }
        // Folded back (flatness 0) is the plain cube again.
        check(projectFaces(many, 0, 1, 0).size() == projectFaces(many, 0, 1).size(), "default flatness changed");
    }

    std::cout << "projection: identity, size, backface culling, painter order, perspective, wrapping, 1–6 faces passed\n";
}
