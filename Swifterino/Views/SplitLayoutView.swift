import SwiftUI
import AppKit

/// Just a single row of side-by-side panes now — both the sidebar toggle
/// and the split button live on `ContentView`'s own toolbar (declared
/// together there so they reliably land in the right toolbar slots instead
/// of drifting when declared across separate views), and vertical splitting
/// (stacking additional rows) has been removed entirely, so the outer
/// `VSplitView` that used to hold multiple rows is gone too.
struct SplitLayoutView: View {
    var store: ChannelStore
    var emoteManager: EmoteManager
    /// How much leading space the docked/pinned sidebar's glass currently
    /// occupies on top of this view, or 0 when it isn't shown. Passed
    /// through to `ResizableSplitRow` so the row can reserve that much
    /// leading padding for panes at rest while still handing its
    /// `ScrollView` the *full*, un-reduced width — see the comment on
    /// `sidebarLeadingInset` there for why that split matters for Liquid
    /// Glass compositing.
    var sidebarLeadingInset: CGFloat = 0
    /// Center of the sidebar toggle in window coordinates, used to keep the
    /// avatar clear only when it is horizontally close to that control.
    var sidebarControlCenterX: CGFloat = 120

    static let dividerWidth: CGFloat = 6

    var body: some View {
        // The row owns a bounded horizontal scroll view. With one or two
        // panes it uses the whole available width; from the third pane on,
        // it keeps each pane at a stable width and exposes only a small
        // preview of the third one until the user scrolls right.
        ResizableSplitRow(
            store: store,
            emoteManager: emoteManager,
            sidebarControlCenterX: sidebarControlCenterX,
            sidebarLeadingInset: sidebarLeadingInset
        )
            // Keeps the saved layout (for Settings ▸ Layout ▸ Restore Layout) current.
            // Structure only: pane widths change on every event of a divider
            // drag and are saved when the drag ends (see `ResizableSplitRow.divider`),
            // not encoded and written to UserDefaults once per frame.
            .onChange(of: store.layoutStructure) { _, _ in store.persistLayout() }
            .onChange(of: store.activePaneID) { _, _ in store.persistLayout() }
    }
}

/// A lightweight, fully SwiftUI-native replacement for `HSplitView`.
///
/// `HSplitView` wraps AppKit's `NSSplitView`, and structurally removing one
/// of its arranged subviews — exactly what happens when a pane is closed —
/// doesn't reliably make it reclaim that space for the remaining subviews on
/// macOS 26. The freed width can get stranded in the split view's internal
/// state, so its *reported* size ends up wider than what's actually visible
/// — which is what was pushing the sidebar and first pane off the left edge
/// of the window after adding splits and then closing them again.
///
/// Doing the layout ourselves with plain `GeometryReader` math sidesteps
/// that AppKit bridge entirely: there's no hidden internal split-view state
/// left over after a pane closes, because there's no `NSSplitView` at all.
private struct ResizableSplitRow: View {
    var store: ChannelStore
    var emoteManager: EmoteManager
    var sidebarControlCenterX: CGFloat = 120
    /// How much leading width the docked sidebar's glass currently covers.
    /// Used two different ways below, deliberately kept separate:
    /// 1. It's subtracted from the geometry before doing any pane-fitting
    ///    math, so panes are sized and proportioned against the space
    ///    that's actually *usable* at rest — exactly as if the sidebar
    ///    still reflowed layout the old way.
    /// 2. It's applied as a leading `safeAreaInset` on the `ScrollView`
    ///    itself (not baked into that view's `.frame`), so the scroll
    ///    view's own bounds still span the *entire* width, all the way
    ///    under the sidebar. That's what lets Liquid Glass actually work:
    ///    the sidebar's backdrop blur can only show real chat content
    ///    through it if that content genuinely extends into the same
    ///    screen region behind the glass. A `ScrollView` whose frame
    ///    stops short of the sidebar (the previous approach, via an outer
    ///    `HStack` reflowing this row away from it) never puts any pane
    ///    pixels there at all — so once panes overflow into their own
    ///    horizontal scroll and get nudged left, there's nothing behind
    ///    the sidebar to blur, and any pane content that does end up in
    ///    that region (e.g. from `.clipped()` racing a live resize) paints
    ///    as flat, un-blurred pixels over the glass instead of through it.
    ///    `safeAreaInset` keeps the *content* clear of the sidebar at rest
    ///    while leaving the `ScrollView`'s own hit-testable, paintable
    ///    bounds full width, so scrolling can deliberately slide pane
    ///    content back underneath it, correctly composited.
    var sidebarLeadingInset: CGFloat = 0

    /// Snapshot of every pane's flex weight at the moment a divider drag
    /// begins, keyed by which divider is being dragged. Computing from this
    /// fixed starting point plus the drag's total translation (rather than
    /// compounding a delta every frame) keeps the drag numerically stable.
    @State private var dragStartFlexes: [SplitPane.ID: CGFloat] = [:]
    @State private var rowPosition = ScrollPosition(edge: .leading)

    var body: some View {
        GeometryReader { geo in
            let panes = store.layoutRows.first?.panes ?? []
            let dividerCount = max(0, panes.count - 1)
            // The width panes are actually fit and proportioned against —
            // i.e. what's left once the sidebar's glass is excluded — kept
            // distinct from `geo.size.width` (the row's true, full-bleed
            // geometry) below.
            let viewportWidth = max(0, geo.size.width - sidebarLeadingInset)
            let totalFlex = max(panes.reduce(0) { $0 + $1.flex }, 0.0001)
            let paneWidthWhenOverflowing = max(ChannelStore.paneMinWidth, viewportWidth * 0.4)
            // Two panes continue to fit exactly. Starting with the third,
            // two panes take 80% of the viewport and the next gets a 20%
            // preview; every remaining pane is offscreen to the right.
            let rowWidth = panes.count <= 2
                ? viewportWidth
                : CGFloat(panes.count) * paneWidthWhenOverflowing + CGFloat(dividerCount) * SplitLayoutView.dividerWidth
            let usableRowWidth = max(0, rowWidth - CGFloat(dividerCount) * SplitLayoutView.dividerWidth)
            let pointsPerFlexUnit = usableRowWidth / totalFlex

            // One or two panes always fit, so the row has nothing to scroll
            // then. The axis stays `.horizontal` regardless: a `ScrollView`
            // with an empty axis set stops turning the sidebar's leading
            // safe area into a content margin (the pane ended up laid out
            // under the sidebar) and sits in the way of the panes' own
            // vertical scrolling. The overscroll is handled by
            // `.scrollBounceBehavior(.basedOnSize)` below instead.
            let overflows = panes.count > 2

            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    ForEach(Array(panes.enumerated()), id: \.element.id) { index, pane in
                        // The row's right edge in window space: beside the native
                        // sidebar the row no longer starts at the window's left
                        // edge, but still ends at its right edge, where the
                        // search/split pill is.
                        let splitButtonCenterX = geo.frame(in: .named(ChannelStore.windowContentSpace)).maxX
                            - ContentView.controlEdgeInset - ContentView.trailingControlsWidth / 2
                        let paneWidth = max(0, pane.flex * pointsPerFlexUnit)
                        SplitPaneView(
                            store: store,
                            paneID: pane.id,
                            channelID: pane.channelID,
                            emoteManager: emoteManager,
                            canClose: panes.count > 1,
                            sidebarControlCenterX: sidebarControlCenterX,
                            splitControlCenterX: splitButtonCenterX
                        )
                        // The docked sidebar is a leading safe-area inset on
                        // this scroll view. At rest no pane overlaps it, but as
                        // the row scrolls a pane slides under it, and SwiftUI
                        // then hands that overlap to the pane as a safe area —
                        // shrinking its content (the chat text re-wrapped) to
                        // stay clear of the sidebar. A pane should just slide
                        // under the glass at full size.
                        .ignoresSafeArea(.container, edges: .horizontal)
                        .frame(width: paneWidth)
                        .clipped()

                        if index < panes.count - 1 {
                            divider(
                                before: pane.id,
                                after: panes[index + 1].id,
                                pointsPerFlexUnit: pointsPerFlexUnit
                            )
                        }
                    }
                }
                .frame(width: rowWidth, height: geo.size.height, alignment: .leading)
            }
            .scrollIndicators(.never)
            // The row always rubber-bands at its ends, also when one or two
            // panes fit exactly and there is nothing to scroll to.
            .scrollBounceBehavior(.always, axes: .horizontal)
            .scrollPosition($rowPosition)
            // Closing panes while scrolled right must not leave the row offset.
            .onChange(of: overflows) { _, overflows in
                if !overflows { rowPosition.scrollTo(edge: .leading) }
            }
            // Reserves `sidebarLeadingInset` as padding on the *content*
            // only — see the type-level comment above for why this has to
            // be a safe-area inset on the scroll view itself rather than a
            // reduced `.frame`.
            .safeAreaInset(edge: .leading, spacing: 0) {
                Color.clear.frame(width: sidebarLeadingInset)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .leading)
            // Kept in sync on `ChannelStore` so `addPane` knows how much
            // *usable* width the row actually has to work with right now
            // (i.e. already excluding the sidebar) — see the comment on
            // `lastRowContentWidth` for why this matters for keeping split
            // panes equally sized instead of shrinking to `paneMinWidth`
            // the moment a new one is added.
            .onChange(of: viewportWidth, initial: true) { _, newValue in
                store.lastRowContentWidth = newValue
            }
        }
        // Do not advertise a fixed minimum width to the surrounding layout:
        // its job is to offer this row all remaining window width. The
        // app/window minimum size still protects the practical lower
        // bound, while this lets the row grow and shrink with the window.
        .frame(maxWidth: .infinity, minHeight: ChannelStore.paneMinHeight, maxHeight: .infinity)
    }

    private func divider(before leadingID: SplitPane.ID, after trailingID: SplitPane.ID, pointsPerFlexUnit: CGFloat) -> some View {
        Divider()
            .frame(width: SplitLayoutView.dividerWidth)
            .contentShape(Rectangle())
            .onHover { hovering in
                if hovering {
                    NSCursor.resizeLeftRight.push()
                } else {
                    NSCursor.pop()
                }
            }
            .gesture(
                // Global space on purpose: the divider moves as the panes
                // resize. In the default local space the translation is
                // measured against the moving divider, which feeds each
                // change back into the next sample and makes the panes shake.
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        if dragStartFlexes[leadingID] == nil || dragStartFlexes[trailingID] == nil {
                            let panes = store.layoutRows.first?.panes ?? []
                            dragStartFlexes = Dictionary(uniqueKeysWithValues: panes.map { ($0.id, $0.flex) })
                        }
                        guard pointsPerFlexUnit > 0,
                              let startLeading = dragStartFlexes[leadingID],
                              let startTrailing = dragStartFlexes[trailingID] else { return }

                        let deltaFlex = value.translation.width / pointsPerFlexUnit
                        let minFlex = ChannelStore.paneMinWidth / pointsPerFlexUnit

                        var newLeading = startLeading + deltaFlex
                        var newTrailing = startTrailing - deltaFlex
                        if newLeading < minFlex {
                            newTrailing -= (minFlex - newLeading)
                            newLeading = minFlex
                        }
                        if newTrailing < minFlex {
                            newLeading -= (minFlex - newTrailing)
                            newTrailing = minFlex
                        }
                        store.setFlexes([leadingID: newLeading, trailingID: newTrailing])
                    }
                    .onEnded { _ in
                        dragStartFlexes = [:]
                        store.persistLayout()
                    }
            )
    }
}
