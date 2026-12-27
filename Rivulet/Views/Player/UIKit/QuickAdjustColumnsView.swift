// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Copyright (C) 2025-2026 Bain Gurley

import UIKit
import Combine

// MARK: - Model

/// One adjustable value in Quick Adjust (Style, Size, Zoom, Sync…). Select
/// starts editing, Left/Right then call `onStep`, Select or Back finishes.
struct QuickAdjustSetting {
    let title: String
    let value: () -> String
    let onStep: (Int) -> Void
    /// Refreshes the value when it changes without a step on this row
    /// (Audio Sync's debounced apply, its Reset action).
    var changePublisher: AnyPublisher<Void, Never>? = nil
    var onBeginEditing: (() -> Void)? = nil
    var onEndEditing: (() -> Void)? = nil
    /// Two values (Zoom, Placement, Margin): Select switches to the other one
    /// at once, with no edit mode.
    var flips: Bool = false
}

enum QuickAdjustItem {
    case setting(QuickAdjustSetting)
    /// A track: Select picks it, and the column's checkmark moves to it.
    case track(title: String, detail: String?, source: String? = nil, isSelected: Bool, onSelect: () -> Void)
    /// Runs on Select; receives a closure that retitles the row ("Searching…").
    case action(title: String, run: (_ retitle: @escaping (String) -> Void) -> Void)
    case toggle(title: String, isOn: () -> Bool, onToggle: (Bool) -> Void)
    /// Read-only text, never focused.
    case text(String)
    /// A thin line, between the selected track and the others.
    case separator

    var navigationKind: QuickAdjustNavigator.Kind {
        switch self {
        case .setting(let setting): return setting.flips ? .flip : .setting
        case .track, .action, .toggle: return .choice
        case .text, .separator: return .text
        }
    }

    var isSelectedTrack: Bool {
        if case .track(_, _, _, true, _) = self { return true }
        return false
    }
}

struct QuickAdjustSection {
    let header: String
    let items: [QuickAdjustItem]
}

// MARK: - Navigator

/// Where focus is in Quick Adjust's columns and what each press does, kept
/// apart from the views so it can be tested. Every move here is decided in
/// code: inside the top panel the focus engine never proposes a sibling (see
/// `PlayerTopPanelView`'s header), so the rows hand presses and swipes to this.
struct QuickAdjustNavigator {
    enum Kind: Equatable { case setting, flip, choice, text }
    enum Direction: Equatable { case up, down, left, right }

    struct Position: Hashable {
        var column: Int
        var row: Int
    }

    enum Outcome: Equatable {
        case none
        case moved(Position)
        /// Up from a column's first row: back to the tab bar.
        case exitUp
        case step(Int)
        case beganEditing
        case endedEditing
        case activate(Position)
    }

    let columns: [[Kind]]
    /// The row a column lands on the first time (its selected track).
    let initialRows: [Int: Int]
    private(set) var focus: Position?
    private(set) var isEditing = false
    private var lastRows: [Int: Int] = [:]

    init(columns: [[Kind]], initialRows: [Int: Int] = [:]) {
        self.columns = columns
        self.initialRows = initialRows
    }

    /// Where Down from the tab bar lands: the row last focused, else the
    /// first column with something to focus, on its selected track.
    var entryPosition: Position? {
        if let focus { return focus }
        guard let column = columns.indices.first(where: { !focusableRows(in: $0).isEmpty }) else { return nil }
        return landing(in: column)
    }

    mutating func enter() -> Position? {
        let position = entryPosition
        if let position { land(at: position) }
        return position
    }

    /// Focus reached a row some other way (a touch, the first focus pass).
    mutating func land(at position: Position) {
        focus = position
        lastRows[position.column] = position.row
    }

    mutating func move(_ direction: Direction) -> Outcome {
        guard let focus else { return .none }
        if isEditing {
            switch direction {
            case .left: return .step(-1)
            case .right: return .step(1)
            case .up, .down: return .none
            }
        }
        let rows = focusableRows(in: focus.column)
        switch direction {
        case .up:
            guard let next = rows.last(where: { $0 < focus.row }) else { return .exitUp }
            return moved(to: Position(column: focus.column, row: next))
        case .down:
            guard let next = rows.first(where: { $0 > focus.row }) else { return .none }
            return moved(to: Position(column: focus.column, row: next))
        case .left, .right:
            let step = direction == .left ? -1 : 1
            var column = focus.column + step
            while columns.indices.contains(column) {
                if !focusableRows(in: column).isEmpty { return moved(to: landing(in: column)) }
                column += step
            }
            return .none
        }
    }

    mutating func select() -> Outcome {
        guard let focus else { return .none }
        if isEditing {
            isEditing = false
            return .endedEditing
        }
        switch columns[focus.column][focus.row] {
        case .setting:
            isEditing = true
            return .beganEditing
        case .flip:
            return .step(1)
        case .choice:
            return .activate(focus)
        case .text:
            return .none
        }
    }

    /// Back: finishes an edit and keeps the panel. False lets the panel close.
    mutating func menu() -> Bool {
        guard isEditing else { return false }
        isEditing = false
        return true
    }

    private func focusableRows(in column: Int) -> [Int] {
        columns[column].indices.filter { columns[column][$0] != .text }
    }

    private func landing(in column: Int) -> Position {
        let rows = focusableRows(in: column)
        let candidates = [lastRows[column], initialRows[column]].compactMap { $0 }
        let row = candidates.first(where: rows.contains) ?? rows[0]
        return Position(column: column, row: row)
    }

    private mutating func moved(to position: Position) -> Outcome {
        land(at: position)
        return .moved(position)
    }
}

// MARK: - Pending choice

/// A choice stepped through while editing but applied only when the edit
/// ends, and only if it changed: Quality, whose every apply restarts the
/// stream.
final class PendingChoice<Value: Equatable> {
    let choices: [Value]
    private(set) var preview: Value
    private var original: Value

    init(choices: [Value], current: Value) {
        self.choices = choices
        preview = current
        original = current
    }

    func begin(current: Value) {
        original = current
        preview = current
    }

    /// Wraps, like the old Quality stepper.
    func step(by steps: Int) {
        guard !choices.isEmpty else { return }
        let index = choices.firstIndex(of: preview) ?? 0
        let count = choices.count
        preview = choices[((index + steps) % count + count) % count]
    }

    /// The value to apply, or nil when the edit ended where it started.
    func commit() -> Value? {
        defer { original = preview }
        return preview == original ? nil : preview
    }
}

// MARK: - Tab content

/// What `PlayerTopPanelView` asks of a tab's content.
protocol QuickAdjustTabContent: AnyObject {
    /// Back: true when the tab used it (finished an edit) and the panel stays.
    func handleMenuPress() -> Bool
}

/// A tab of Quick Adjust: one or two columns of sections under small gray
/// headers. A long column (a track list) scrolls inside itself.
final class QuickAdjustColumnsView: UIView, QuickAdjustTabContent {

    enum Metrics {
        /// Quick Adjust's text size, kept from the single-column panel
        /// (`CardTrackListView` at a 1.18 row scale).
        static let titleFont = UIFont.systemFont(ofSize: 29.5, weight: .medium)
        static let valueFont = UIFont.monospacedDigitSystemFont(ofSize: 27, weight: .medium)
        static let detailFont = UIFont.systemFont(ofSize: 24, weight: .medium)
        static let headerFont = UIFont.systemFont(ofSize: 21, weight: .semibold)
        static let rowHeight: CGFloat = 58
        static let twoLineRowHeight: CGFloat = 96
        static let rowSpacing: CGFloat = 5
        static let headerHeight: CGFloat = 30
        static let sectionGap: CGFloat = 12
        static let columnGap: CGFloat = 56
        /// The whole tab's width; a column is half of it, less the gap.
        static let width: CGFloat = 1320
        static var columnWidth: CGFloat { (width - columnGap) / 2 }
        /// Room for a focused row's growth and shadow inside a clipping column.
        static let columnInset: CGFloat = 8
        static let headerColor = UIColor.white.withAlphaComponent(0.5)
        static let secondaryColor = UIColor.white.withAlphaComponent(0.8)
    }

    /// Up past a column's first row.
    var onUpAtStart: (() -> Void)?

    private(set) var navigator: QuickAdjustNavigator
    private let columnItems: [[QuickAdjustItem]]
    private var rowViews: [[QuickAdjustRowView?]] = []
    private var scrollViews: [UIScrollView] = []
    private var columnHeights: [NSLayoutConstraint] = []
    private var naturalHeights: [CGFloat] = []
    private var scrollHeights: [CGFloat] = []
    private var pinnedHeights: [CGFloat] = []
    /// Items held above a column's scrolling list (the selected track, its line).
    private var pinnedCounts: [Int] = []
    /// Rows that open a section, per column: scrolling to one shows its header too.
    private var sectionStarts: [Set<Int>] = []
    private let repeater = HoldRepeater()
    private var cancellables = Set<AnyCancellable>()

    init(columns: [[QuickAdjustSection]]) {
        let items = columns.map { $0.flatMap(\.items) }
        columnItems = items
        var initial: [Int: Int] = [:]
        for (column, list) in items.enumerated() {
            if let row = list.firstIndex(where: \.isSelectedTrack) { initial[column] = row }
        }
        navigator = QuickAdjustNavigator(columns: items.map { $0.map(\.navigationKind) }, initialRows: initial)
        super.init(frame: .zero)
        build(columns)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: Layout

    private func build(_ columns: [[QuickAdjustSection]]) {
        let row = UIStackView()
        row.axis = .horizontal
        row.alignment = .top
        row.distribution = .fillEqually
        row.spacing = Metrics.columnGap
        addSubview(row)
        row.translatesAutoresizingMaskIntoConstraints = false
        let count = CGFloat(max(columns.count, 1))
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor),
            row.centerXAnchor.constraint(equalTo: centerXAnchor),
            row.widthAnchor.constraint(equalToConstant: count * Metrics.columnWidth + (count - 1) * Metrics.columnGap),
            row.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
            widthAnchor.constraint(equalToConstant: Metrics.width),
        ])

        var stacks: [UIStackView] = []
        var pinnedStacks: [UIStackView] = []
        for (columnIndex, sections) in columns.enumerated() {
            // A track list keeps its header, the selected track and the line
            // under it fixed above the rest, which scrolls beneath them.
            let items = columnItems[columnIndex]
            let pinCount: Int
            if items.count > 2, items[0].isSelectedTrack, case .separator = items[1] { pinCount = 2 } else { pinCount = 0 }
            pinnedCounts.append(pinCount)
            let pinned = UIStackView()
            pinned.axis = .vertical
            pinned.spacing = Metrics.rowSpacing
            pinned.isLayoutMarginsRelativeArrangement = true
            pinned.directionalLayoutMargins = NSDirectionalEdgeInsets(
                top: Metrics.columnInset, leading: Metrics.columnInset, bottom: 0, trailing: Metrics.columnInset)
            pinned.isHidden = pinCount == 0
            let scroll = UIScrollView()
            scroll.clipsToBounds = true
            scroll.showsVerticalScrollIndicator = false
            let stack = UIStackView()
            stack.axis = .vertical
            stack.spacing = Metrics.rowSpacing
            scroll.addSubview(stack)
            stack.translatesAutoresizingMaskIntoConstraints = false
            let inset = Metrics.columnInset
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: inset),
                stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -inset),
                stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: inset),
                stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -inset),
                stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -2 * inset),
            ])

            var views: [QuickAdjustRowView?] = []
            var starts = Set<Int>()
            var itemIndex = 0
            for (sectionIndex, section) in sections.enumerated() {
                starts.insert(itemIndex)
                let header = UILabel()
                header.text = section.header.uppercased()
                header.font = Metrics.headerFont
                header.textColor = Metrics.headerColor
                header.heightAnchor.constraint(equalToConstant: Metrics.headerHeight).isActive = true
                if sectionIndex > 0, let last = stack.arrangedSubviews.last {
                    stack.setCustomSpacing(Metrics.sectionGap, after: last)
                }
                (pinCount > 0 && sectionIndex == 0 ? pinned : stack).addArrangedSubview(header)
                for item in section.items {
                    let index = itemIndex
                    itemIndex += 1
                    let target = index < pinCount ? pinned : stack
                    if case .text(let text) = item {
                        target.addArrangedSubview(Self.textRow(text))
                        views.append(nil)
                        continue
                    }
                    if case .separator = item {
                        target.addArrangedSubview(Self.separatorRow())
                        views.append(nil)
                        continue
                    }
                    let view = QuickAdjustRowView(item: item)
                    view.onInput = { [weak self] input in
                        self?.handle(input, at: QuickAdjustNavigator.Position(column: columnIndex, row: index))
                    }
                    view.onInputEnded = { [weak self] in self?.repeater.end() }
                    if case .setting(let setting) = item, let publisher = setting.changePublisher {
                        publisher.receive(on: DispatchQueue.main)
                            .sink { [weak view] in view?.refreshValue() }
                            .store(in: &cancellables)
                    }
                    target.addArrangedSubview(view)
                    views.append(view)
                }
            }
            rowViews.append(views)
            sectionStarts.append(starts)
            scrollViews.append(scroll)
            stacks.append(stack)
            pinnedStacks.append(pinned)
            let column = UIStackView(arrangedSubviews: [pinned, scroll])
            column.axis = .vertical
            row.addArrangedSubview(column)
        }

        // Each column hugs its rows until the panel sets a height
        // (`limitHeight`); past that, it scrolls.
        func fitted(_ view: UIView, width: CGFloat) -> CGFloat {
            view.systemLayoutSizeFitting(
                CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
                withHorizontalFittingPriority: .required,
                verticalFittingPriority: .fittingSizeLevel).height
        }
        pinnedHeights = columns.indices.map { column in
            pinnedCounts[column] > 0 ? fitted(pinnedStacks[column], width: Metrics.columnWidth) : 0
        }
        scrollHeights = columns.indices.map { column in
            fitted(stacks[column], width: Metrics.columnWidth - 2 * Metrics.columnInset) + 2 * Metrics.columnInset
        }
        naturalHeights = columns.indices.map { pinnedHeights[$0] + scrollHeights[$0] }
        for (column, scroll) in scrollViews.enumerated() {
            let height = scroll.heightAnchor.constraint(equalToConstant: scrollHeights[column])
            height.isActive = true
            columnHeights.append(height)
        }
    }

    /// The tallest column's own height.
    var naturalHeight: CGFloat { naturalHeights.max() ?? 0 }

    /// The tallest column without tracks: what the panel shows in full.
    /// Track lists scroll past it.
    var settingsHeight: CGFloat {
        naturalHeights.indices.filter { column in
            !columnItems[column].contains { if case .track = $0 { return true } else { return false } }
        }.map { naturalHeights[$0] }.max() ?? 0
    }

    /// Every column stops at `height` and scrolls the rest.
    func limitHeight(to height: CGFloat) {
        for (column, constraint) in columnHeights.enumerated() {
            constraint.constant = max(0, min(scrollHeights[column], height - pinnedHeights[column]))
        }
    }

    private static func separatorRow() -> UIView {
        let container = UIView()
        container.isUserInteractionEnabled = false
        let line = UIView()
        line.backgroundColor = UIColor.white.withAlphaComponent(0.25)
        container.addSubview(line)
        line.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            // Clear of a focused row's growth and shadow above it.
            container.heightAnchor.constraint(equalToConstant: 17),
            line.heightAnchor.constraint(equalToConstant: 1),
            line.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            line.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: QuickAdjustRowView.textInset),
            line.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -QuickAdjustRowView.textInset),
        ])
        return container
    }

    private static func textRow(_ text: String) -> UIView {
        let label = UILabel()
        label.text = text
        label.font = Metrics.titleFont
        label.textColor = Metrics.secondaryColor
        label.numberOfLines = 0
        let container = UIView()
        container.isUserInteractionEnabled = false
        container.addSubview(label)
        label.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: 6),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6),
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: QuickAdjustRowView.textInset),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -QuickAdjustRowView.textInset),
        ])
        return container
    }

    // MARK: Focus

    private func rowView(at position: QuickAdjustNavigator.Position?) -> QuickAdjustRowView? {
        guard let position, rowViews.indices.contains(position.column),
              rowViews[position.column].indices.contains(position.row) else { return nil }
        return rowViews[position.column][position.row]
    }

    override var preferredFocusEnvironments: [UIFocusEnvironment] {
        rowView(at: navigator.entryPosition).map { [$0] } ?? []
    }

    override func didUpdateFocus(in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator) {
        super.didUpdateFocus(in: context, with: coordinator)
        guard let next = context.nextFocusedView as? QuickAdjustRowView else { return }
        for (column, views) in rowViews.enumerated() {
            if let row = views.firstIndex(where: { $0 === next }) {
                navigator.land(at: .init(column: column, row: row))
                scrollIntoView(next, column: column, row: row)
                return
            }
        }
    }

    private func moveFocus(to position: QuickAdjustNavigator.Position) {
        guard let view = rowView(at: position) else { return }
        scrollIntoView(view, column: position.column, row: position.row)
        setNeedsFocusUpdate()
        updateFocusIfNeeded()
    }

    /// A section's first row brings its header along; the column's first
    /// row scrolls to the very top.
    private func scrollIntoView(_ view: UIView, column: Int, row: Int) {
        guard scrollViews.indices.contains(column), row >= pinnedCounts[column] else { return }
        let scroll = scrollViews[column]
        scroll.layoutIfNeeded()
        var frame = view.convert(view.bounds, to: scroll).insetBy(dx: 0, dy: -Metrics.columnInset)
        if sectionStarts[column].contains(row) {
            let lift = Metrics.headerHeight + Metrics.rowSpacing
            frame.origin.y -= lift
            frame.size.height += lift
        }
        if frame.minY <= Metrics.columnInset + Metrics.headerHeight + Metrics.sectionGap { frame.origin.y = 0 }
        scroll.scrollRectToVisible(frame, animated: window != nil)
    }

    // MARK: Input

    /// Rows forward arrows, swipes and Select here.
    func handle(_ input: QuickAdjustRowView.Input, at position: QuickAdjustNavigator.Position) {
        if navigator.focus != position { navigator.land(at: position) }
        switch input {
        case .select:
            apply(navigator.select())
        case .direction(let direction, let held):
            let repeats = held && (navigator.isEditing
                ? direction == .left || direction == .right
                : direction == .up || direction == .down)
            if repeats {
                repeater.begin { [weak self] in
                    guard let self else { return }
                    self.apply(self.navigator.move(direction))
                }
            } else {
                apply(navigator.move(direction))
            }
        }
    }

    func handleMenuPress() -> Bool {
        let wasEditing = navigator.isEditing
        guard navigator.menu() else { return false }
        if wasEditing { finishEditing() }
        return true
    }

    private func apply(_ outcome: QuickAdjustNavigator.Outcome) {
        switch outcome {
        case .none:
            break
        case .moved(let position):
            moveFocus(to: position)
        case .exitUp:
            repeater.end()
            onUpAtStart?()
        case .step(let steps):
            guard let view = rowView(at: navigator.focus), case .setting(let setting) = view.item else { return }
            setting.onStep(steps)
            view.refreshValue()
        case .beganEditing:
            guard let view = rowView(at: navigator.focus), case .setting(let setting) = view.item else { return }
            setting.onBeginEditing?()
            view.isEditing = true
        case .endedEditing:
            finishEditing()
        case .activate(let position):
            activate(at: position)
        }
    }

    private func finishEditing() {
        repeater.end()
        guard let view = rowView(at: navigator.focus), case .setting(let setting) = view.item else { return }
        view.isEditing = false
        setting.onEndEditing?()
        view.refreshValue()
    }

    private func activate(at position: QuickAdjustNavigator.Position) {
        guard let view = rowView(at: position) else { return }
        switch view.item {
        case .track(_, _, _, _, let onSelect):
            onSelect()
            rowViews[position.column].forEach { row in
                guard let row, case .track = row.item else { return }
                row.isChecked = row === view
            }
        case .action(_, let run):
            run { [weak view] title in view?.setTitle(title) }
        case .toggle(_, let isOn, let onToggle):
            onToggle(!isOn())
            view.refreshValue()
        case .setting, .text, .separator:
            break
        }
    }
}

// MARK: - Row

/// A Quick Adjust row: a setting (title, value, and arrows while editing), a
/// track or toggle (checkmark), or an action. Every arrow, swipe and Select
/// goes to the owning columns view.
final class QuickAdjustRowView: UIView {

    enum Input: Equatable {
        case direction(QuickAdjustNavigator.Direction, held: Bool)
        case select
    }

    static let textInset: CGFloat = 24
    private static let checkColumn: CGFloat = 60

    let item: QuickAdjustItem
    var onInput: ((Input) -> Void)?
    var onInputEnded: (() -> Void)?

    var isEditing = false {
        didSet { applyFocus(isFocused) }
    }

    var isChecked: Bool {
        get { !checkmark.isHidden }
        set { checkmark.isHidden = !newValue }
    }

    private let pill = UIView()
    private let content = UIView()
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let valueLabel = UILabel()
    private let leftArrow = UIImageView(image: UIImage(systemName: "chevron.left"))
    private let rightArrow = UIImageView(image: UIImage(systemName: "chevron.right"))
    private let checkmark = UIImageView(image: UIImage(
        systemName: "checkmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 24, weight: .bold)))
    private var swipeBinding: DirectionalInputBinding?

    private var isSetting: Bool {
        if case .setting = item { return true }
        return false
    }

    /// Settings and toggles rest in a faint box; tracks and actions do not.
    private var isBoxed: Bool {
        switch item {
        case .setting, .toggle: return true
        default: return false
        }
    }

    init(item: QuickAdjustItem) {
        self.item = item
        super.init(frame: .zero)
        typealias M = QuickAdjustColumnsView.Metrics

        pill.layer.cornerRadius = 22
        pill.layer.cornerCurve = .continuous
        pill.layer.shadowColor = UIColor.black.cgColor
        pill.layer.shadowOffset = CGSize(width: 0, height: 12)
        pill.layer.shadowRadius = 12
        pill.isUserInteractionEnabled = false
        content.isUserInteractionEnabled = false
        addSubview(pill)
        addSubview(content)

        titleLabel.font = M.titleFont
        titleLabel.lineBreakMode = .byTruncatingTail
        detailLabel.font = M.detailFont
        detailLabel.lineBreakMode = .byTruncatingTail
        valueLabel.font = M.valueFont
        valueLabel.textAlignment = .right
        valueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        valueLabel.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let arrowConfig = UIImage.SymbolConfiguration(pointSize: 20, weight: .bold)
        [leftArrow, rightArrow].forEach {
            $0.preferredSymbolConfiguration = arrowConfig
            $0.contentMode = .center
            $0.isHidden = true
        }
        checkmark.contentMode = .center
        checkmark.isHidden = true

        [content, titleLabel, detailLabel, valueLabel, leftArrow, rightArrow, checkmark].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
        }
        [titleLabel, detailLabel, valueLabel, leftArrow, rightArrow, checkmark].forEach(content.addSubview)

        var detail: String?
        var leading = Self.textInset
        switch item {
        case .setting(let setting):
            titleLabel.text = setting.title
            valueLabel.text = setting.value()
        case .track(let title, let trackDetail, let source, let isSelected, _):
            titleLabel.text = title
            detail = trackDetail
            valueLabel.text = source
            checkmark.isHidden = !isSelected
            leading = Self.checkColumn
        case .action(let title, _):
            titleLabel.text = title
        case .toggle(let title, let isOn, _):
            // On/Off at the right, like a setting's value, so the titles line
            // up with the settings above them.
            titleLabel.text = title
            valueLabel.text = isOn() ? "On" : "Off"
        case .text(let text):
            titleLabel.text = text
        case .separator:
            break
        }
        let hasDetail = !(detail?.isEmpty ?? true)
        detailLabel.text = detail
        detailLabel.isHidden = !hasDetail

        var constraints = [
            heightAnchor.constraint(equalToConstant: hasDetail ? M.twoLineRowHeight : M.rowHeight),
            content.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
            titleLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: leading),
            detailLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            detailLabel.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -Self.textInset),
            checkmark.centerXAnchor.constraint(equalTo: content.leadingAnchor, constant: Self.checkColumn / 2 + 4),
            checkmark.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),

            rightArrow.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            rightArrow.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            leftArrow.trailingAnchor.constraint(equalTo: valueLabel.leadingAnchor, constant: -12),
            leftArrow.centerYAnchor.constraint(equalTo: content.centerYAnchor),
        ]
        let hasValue = !(valueLabel.text?.isEmpty ?? true)
        if case .track = item {
            // A track's source (a download's): on the first line, level with
            // the language and right-aligned. The language gives way first.
            constraints += [
                valueLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -Self.textInset),
                valueLabel.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
                titleLabel.trailingAnchor.constraint(
                    lessThanOrEqualTo: hasValue ? valueLabel.leadingAnchor : content.trailingAnchor,
                    constant: hasValue ? -16 : -Self.textInset),
            ]
        } else {
            // A setting's value, with room for the edit arrows either side.
            constraints += [
                valueLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -44),
                valueLabel.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            ]
            if hasValue || isSetting {
                constraints.append(titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: leftArrow.leadingAnchor, constant: -12))
            } else {
                constraints.append(titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -Self.textInset))
            }
        }
        if hasDetail {
            // The release gets the whole second line.
            constraints += [
                titleLabel.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
                detailLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 6),
            ]
        } else {
            constraints.append(titleLabel.centerYAnchor.constraint(equalTo: content.centerYAnchor))
        }
        NSLayoutConstraint.activate(constraints)
        applyFocus(false)

        // The touch-remote twin of the press handling below: an iPhone Remote
        // sends swipes and never an arrow press.
        swipeBinding = DirectionalInputBinding(
            gatedSwipesOn: self,
            directions: [.left, .right, .up, .down],
            shouldHandle: { [weak self] _ in self?.isFocused == true },
            onSwipe: { [weak self] direction in
                self?.onInput?(.direction(Self.direction(direction), held: false))
            })
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func direction(_ direction: DirectionalInputBinding.Direction) -> QuickAdjustNavigator.Direction {
        switch direction {
        case .up: return .up
        case .down: return .down
        case .left: return .left
        case .right: return .right
        }
    }

    override var canBecomeFocused: Bool { true }

    func refreshValue() {
        switch item {
        case .setting(let setting): valueLabel.text = setting.value()
        case .toggle(_, let isOn, _): valueLabel.text = isOn() ? "On" : "Off"
        default: break
        }
    }

    func setTitle(_ title: String) { titleLabel.text = title }

    // MARK: Presses

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses {
            let direction: QuickAdjustNavigator.Direction?
            switch press.type {
            case .upArrow: direction = .up
            case .downArrow: direction = .down
            case .leftArrow: direction = .left
            case .rightArrow: direction = .right
            case .select:
                onInput?(.select)
                return
            default: direction = nil
            }
            if let direction {
                onInput?(.direction(direction, held: true))
                return
            }
        }
        super.pressesBegan(presses, with: event)
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if presses.contains(where: { Self.handledTypes.contains($0.type) }) {
            onInputEnded?()
            return
        }
        super.pressesEnded(presses, with: event)
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if presses.contains(where: { Self.handledTypes.contains($0.type) }) {
            onInputEnded?()
            return
        }
        super.pressesCancelled(presses, with: event)
    }

    private static let handledTypes: Set<UIPress.PressType> = [.upArrow, .downArrow, .leftArrow, .rightArrow, .select]

    // MARK: Focus look

    override func layoutSubviews() {
        super.layoutSubviews()
        applyFocus(isFocused)
    }

    override func didUpdateFocus(in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator) {
        super.didUpdateFocus(in: context, with: coordinator)
        let focused = context.nextFocusedView === self
        // A name too long for the row scrolls while focused and ends in "…"
        // at rest. Turning the marquee off does not restore the mode.
        for label in [titleLabel, detailLabel] {
            label.enablesMarqueeWhenAncestorFocused = focused
            if !focused { label.lineBreakMode = .byTruncatingTail }
        }
        coordinator.animateFocusChange(gained: focused) { self.applyFocus(focused) }
    }

    private func applyFocus(_ focused: Bool) {
        let growth: CGFloat = focused ? 4 : 0
        pill.frame = bounds.insetBy(dx: -growth, dy: -growth)
        pill.layer.cornerRadius = 22 + growth
        pill.layer.shadowPath = UIBezierPath(roundedRect: pill.bounds, cornerRadius: pill.layer.cornerRadius).cgPath
        pill.layer.shadowOpacity = focused ? 0.3 : 0
        if focused {
            pill.backgroundColor = .white
            pill.layer.borderWidth = 0
        } else if isBoxed {
            pill.backgroundColor = UIColor.white.withAlphaComponent(0.08)
            pill.layer.borderWidth = 1
            pill.layer.borderColor = UIColor.white.withAlphaComponent(0.2).cgColor
        } else {
            pill.backgroundColor = .clear
            pill.layer.borderWidth = 0
        }
        let ink: UIColor = focused ? .black : .white
        titleLabel.textColor = ink
        checkmark.tintColor = ink
        detailLabel.textColor = focused ? UIColor.black.withAlphaComponent(0.6) : QuickAdjustColumnsView.Metrics.secondaryColor
        valueLabel.textColor = focused ? (isEditing ? .black : UIColor.black.withAlphaComponent(0.6))
            : QuickAdjustColumnsView.Metrics.secondaryColor
        let showsArrows = focused && isEditing
        [leftArrow, rightArrow].forEach {
            $0.isHidden = !showsArrows
            $0.tintColor = .black
        }
    }
}
