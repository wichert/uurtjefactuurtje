import LibraryStore
import SwiftUI

@MainActor struct WeeklyReportView: View {
    let reports: ReportsPresentation
    let locale: Locale
    @State private var navigationError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            filterAndLegendHeader
            if let navigationError {
                Text(navigationError).foregroundStyle(.red)
            }
            if !reports.weekDayHeaders.isEmpty {
                weekNavigationBar
                weekCalendarTimeline
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var filterAndLegendHeader: some View {
        HStack(spacing: 16) {
            Picker(
                "Project",
                selection: Binding<UUID?>(
                    get: { reports.selectedProjectID },
                    set: { reports.selectProjectFilter($0) }
                )
            ) {
                Text("All Projects").tag(UUID?.none)
                ForEach(reports.visibleProjects) { project in
                    Text(project.name).tag(Optional(project.id))
                }
            }
            .frame(maxWidth: 260)

            if !reports.weekProjectLegend.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(reports.weekProjectLegend) { item in
                            HStack(spacing: 5) {
                                Text(item.markerSymbol)
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(item.swatchColor)
                                Text(item.name)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.primary)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                Capsule()
                                    .fill(item.swatchColor.opacity(0.15))
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(item.swatchColor.opacity(0.6), lineWidth: 1)
                            )
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var weekNavigationBar: some View {
        let headers = reports.weekDayHeaders
        return HStack(spacing: 12) {
            Button("Previous") { move(-1) }
            Button("This Week") { reports.showThisWeek() }
            Button("Next") { move(1) }
            Spacer()
            if let first = headers.first?.date, let last = headers.last?.date {
                let startLabel = ReportFormatting.day(first, calendar: reports.calendar, locale: locale)
                let endLabel = ReportFormatting.day(last, calendar: reports.calendar, locale: locale)
                Text("\(startLabel) – \(endLabel)")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            WeekTotalLabel(reports: reports)
        }
    }

    private var weekCalendarTimeline: some View {
        let headers = reports.weekDayHeaders
        let hourRange = reports.weekPlotHourRange
        let startHour = hourRange.lowerBound
        let endHour = hourRange.upperBound
        let totalMinutes = Double(max(60, (endHour - startHour) * 60))
        let axisWidth: CGFloat = 56
        let headerHeight: CGFloat = 46

        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                Color.clear
                    .frame(width: axisWidth, height: headerHeight)
                ForEach(Array(headers.enumerated()), id: \.offset) { dayIndex, header in
                    DayColumnHeaderView(
                        reports: reports,
                        header: header,
                        dayIndex: dayIndex,
                        locale: locale
                    )
                    .frame(maxWidth: .infinity, minHeight: headerHeight)
                }
            }
            .background(Color(nsColor: .controlBackgroundColor))
            .overlay(alignment: .bottom) {
                Divider()
            }

            GeometryReader { geometry in
                let plotHeight = max(80, geometry.size.height - 16)
                let topInset: CGFloat = 8
                ZStack(alignment: .topLeading) {
                    hourGridLines(
                        startHour: startHour,
                        endHour: endHour,
                        axisWidth: axisWidth,
                        plotHeight: plotHeight,
                        topInset: topInset
                    )

                    HStack(spacing: 0) {
                        Color.clear
                            .frame(width: axisWidth, height: plotHeight)
                        ForEach(0..<headers.count, id: \.self) { dayIndex in
                            DayTimelineColumnView(
                                reports: reports,
                                dayIndex: dayIndex,
                                startHour: startHour,
                                totalMinutes: totalMinutes,
                                plotHeight: plotHeight,
                                locale: locale
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        }
                    }
                    .padding(.top, topInset)
                }
            }
            .frame(minHeight: 160, maxHeight: .infinity)
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(nsColor: .textBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.secondary.opacity(0.25), lineWidth: 1)
        )
    }

    private func hourGridLines(
        startHour: Int,
        endHour: Int,
        axisWidth: CGFloat,
        plotHeight: CGFloat,
        topInset: CGFloat
    ) -> some View {
        let hoursCount = max(1, endHour - startHour)
        return ZStack(alignment: .topLeading) {
            ForEach(startHour...endHour, id: \.self) { hour in
                let fraction = CGFloat(hour - startHour) / CGFloat(hoursCount)
                let yOffset = topInset + fraction * plotHeight
                HStack(spacing: 6) {
                    Text(ReportFormatting.hourMark(hour * 60, calendar: reports.calendar, locale: locale))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: axisWidth - 8, alignment: .trailing)
                    Rectangle()
                        .fill(Color.secondary.opacity(0.18))
                        .frame(height: 1)
                }
                .offset(y: yOffset - 6)
            }
        }
    }

    private func move(_ offset: Int) {
        let now = Int64(Date().timeIntervalSince1970.rounded(.down))
        do {
            try reports.moveWeek(offset, now: now, calendar: reports.calendar)
            navigationError = nil
        } catch {
            navigationError = "Cannot change week: \(error)"
        }
    }
}

@MainActor private struct WeekTotalLabel: View {
    let reports: ReportsPresentation

    var body: some View {
        Text("Total: \(ReportFormatting.totalTime(seconds: reports.weekTotalSeconds))")
            .font(.headline.monospacedDigit())
    }
}

@MainActor private struct DayColumnHeaderView: View {
    let reports: ReportsPresentation
    let header: WeeklyReportDayHeader
    let dayIndex: Int
    let locale: Locale

    var body: some View {
        let daySeconds = reports.totalForDay(dayIndex)
        VStack(spacing: 2) {
            Text(ReportFormatting.weekdayHeader(header.date, calendar: reports.calendar, locale: locale))
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            Text(ReportFormatting.totalTime(seconds: daySeconds))
                .font(.caption.monospacedDigit())
                .foregroundStyle(daySeconds > 0 ? .primary : .secondary)
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .overlay(alignment: .leading) {
            Divider()
        }
    }
}

@MainActor private struct DayTimelineColumnView: View {
    let reports: ReportsPresentation
    let dayIndex: Int
    let startHour: Int
    let totalMinutes: Double
    let plotHeight: CGFloat
    let locale: Locale

    var body: some View {
        let blocks = reports.blocksForDay(dayIndex)
        let plotStartMinute = Double(startHour * 60)

        GeometryReader { columnGeo in
            let width = max(16, columnGeo.size.width - 6)
            ZStack(alignment: .topLeading) {
                Rectangle()
                    .fill(Color.secondary.opacity(0.15))
                    .frame(width: 1, height: plotHeight)

                // Below the blocks, so a drag can only start on free time.
                NewEntryDragArea(
                    reports: reports,
                    dayIndex: dayIndex,
                    startMinute: plotStartMinute,
                    totalMinutes: totalMinutes,
                    blockWidth: width,
                    locale: locale
                )
                .frame(width: columnGeo.size.width, height: plotHeight)

                ForEach(blocks) { block in
                    let clampedStart = max(plotStartMinute, block.startMinuteOfDay)
                    let clampedEnd = min(plotStartMinute + totalMinutes, max(clampedStart, block.endMinuteOfDay))
                    let topRatio = (clampedStart - plotStartMinute) / totalMinutes
                    let heightRatio = (clampedEnd - clampedStart) / totalMinutes
                    let topY = CGFloat(topRatio) * plotHeight
                    let rawHeight = CGFloat(heightRatio) * plotHeight
                    let blockHeight = max(6, rawHeight)

                    WeekBlockCardView(
                        block: block,
                        calendar: reports.calendar,
                        locale: locale,
                        height: blockHeight,
                        onEdit: {
                            reports.editWeekBlock(block)
                        },
                        onDelete: {
                            reports.deleteWeekBlock(block)
                        }
                    )
                    .frame(width: width, height: blockHeight, alignment: .topLeading)
                    .offset(x: 3, y: min(plotHeight - blockHeight, max(0, topY)))
                }
            }
        }
        .frame(height: plotHeight)
    }
}

/// Drag over free time in a day to add an entry there.
@MainActor private struct NewEntryDragArea: View {
    let reports: ReportsPresentation
    let dayIndex: Int
    let startMinute: Double
    let totalMinutes: Double
    let blockWidth: CGFloat
    let locale: Locale
    @GestureState private var selection: Range<Int>?

    var body: some View {
        GeometryReader { geometry in
            let height = geometry.size.height
            ZStack(alignment: .topLeading) {
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 4)
                            .updating($selection) { value, selection, _ in
                                selection = minutes(value, height: height)
                            }
                            .onEnded { value in
                                if let minutes = minutes(value, height: height) {
                                    reports.addTime(dayIndex: dayIndex, minutes: minutes)
                                }
                            }
                    )
                if let selection {
                    let top = CGFloat((Double(selection.lowerBound) - startMinute) / totalMinutes) * height
                    let selectedHeight = CGFloat(Double(selection.count) / totalMinutes) * height
                    RoundedRectangle(cornerRadius: 5)
                        .fill(Color.accentColor.opacity(0.25))
                        .strokeBorder(Color.accentColor, lineWidth: 1)
                        .overlay(alignment: .topLeading) {
                            Text("\(mark(selection.lowerBound)) – \(mark(selection.upperBound))")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .fixedSize()
                                .padding(.horizontal, 4)
                                .padding(.vertical, 2)
                        }
                        .frame(width: blockWidth, height: selectedHeight)
                        .offset(x: 3, y: top)
                        .allowsHitTesting(false)
                }
            }
        }
        .accessibilityHidden(true)
    }

    private func minutes(_ value: DragGesture.Value, height: CGFloat) -> Range<Int>? {
        func minute(_ position: CGFloat) -> Double { startMinute + Double(position / height) * totalMinutes }
        return reports.draggedTime(
            dayIndex: dayIndex, from: minute(value.startLocation.y), to: minute(value.location.y),
            now: Int64(Date().timeIntervalSince1970.rounded(.down)))
    }

    private func mark(_ minute: Int) -> String {
        ReportFormatting.hourMark(minute, calendar: reports.calendar, locale: locale)
    }
}

private struct WeekBlockCardView: View {
    let block: WeekTimeBlock
    let calendar: Calendar
    let locale: Locale
    let height: CGFloat
    let onEdit: () -> Void
    let onDelete: () -> Void
    @State private var isHovered = false

    private var durationText: String {
        ReportFormatting.totalTime(seconds: block.durationSeconds)
    }

    private var timeRangeText: String {
        block.timeRangeText(calendar: calendar, locale: locale)
    }

    private var tooltipSummary: String {
        let summary = "\(block.projectName)\n\(block.taskName)\n\(timeRangeText)\nDuration: \(durationText)"
        return block.comment.isEmpty ? summary : "\(summary)\n\n\(block.comment)"
    }

    var body: some View {
        let useDarkText = block.style.brightness > 0.72
        let textColor: Color = useDarkText ? .black.opacity(0.88) : .white

        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 5)
                .fill(block.style.fillColor)
            RoundedRectangle(cornerRadius: 5)
                .strokeBorder(block.style.accentColor.opacity(0.9), lineWidth: isHovered ? 1.5 : 1)

            HStack(spacing: 4) {
                ProjectAccentStrip(style: block.style.accentStyle, color: block.style.accentColor)
                    .frame(width: 5)

                if height >= 18 {
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 3) {
                            Text(block.style.markerSymbol)
                                .font(.caption2.weight(.bold))
                            Text(block.taskName)
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                        }
                        if height >= 34 {
                            Text(durationText)
                                .font(.caption2.monospacedDigit())
                                .opacity(0.9)
                                .lineLimit(1)
                        }
                    }
                    .foregroundStyle(textColor)
                    .padding(.vertical, 2)
                    .padding(.trailing, 4)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .contentShape(RoundedRectangle(cornerRadius: 5))
        .onHover { hovering in
            isHovered = hovering
        }
        .onTapGesture(count: 2) {
            isHovered = false
            onEdit()
        }
        .contextMenu {
            Button("Edit…", action: {
                isHovered = false
                onEdit()
            })
            .disabled(!block.isEditable)
            Button("Delete…", role: .destructive, action: {
                isHovered = false
                onDelete()
            })
            .disabled(!block.isEditable)
        }
        .help(tooltipSummary)
        .popover(isPresented: $isHovered, arrowEdge: .trailing) {
            WeekBlockDetails(block: block, timeRangeText: timeRangeText, durationText: durationText)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(block.projectName), \(block.taskName)")
        .accessibilityValue(
            block.comment.isEmpty
                ? "\(timeRangeText), \(durationText)" : "\(timeRangeText), \(durationText), \(block.comment)")
    }
}

/// What hovering over a block shows.
struct WeekBlockDetails: View {
    let block: WeekTimeBlock
    let timeRangeText: String
    let durationText: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Text(block.style.markerSymbol)
                    .foregroundStyle(block.style.accentColor)
                Text(block.projectName)
                    .font(.subheadline.weight(.semibold))
            }
            Text(block.taskName)
                .font(.callout)
            Text(timeRangeText)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            Text("Duration: \(durationText)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            if !block.comment.isEmpty {
                Divider()
                Text(block.comment)
                    .font(.callout)
                    .lineLimit(12)
                    .frame(maxWidth: 260, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
    }
}

private struct ProjectAccentStrip: View {
    let style: ProjectAccentStyle
    let color: Color

    var body: some View {
        GeometryReader { geo in
            switch style {
            case .solid:
                Rectangle()
                    .fill(color)
            case .dashed:
                Path { path in
                    path.move(to: CGPoint(x: geo.size.width / 2, y: 0))
                    path.addLine(to: CGPoint(x: geo.size.width / 2, y: geo.size.height))
                }
                .stroke(color, style: StrokeStyle(lineWidth: geo.size.width, dash: [4, 2]))
            case .doubleBar:
                HStack(spacing: 1) {
                    Rectangle().fill(color).frame(width: 1.5)
                    Rectangle().fill(color).frame(width: 1.5)
                }
            case .dotted:
                Path { path in
                    path.move(to: CGPoint(x: geo.size.width / 2, y: 0))
                    path.addLine(to: CGPoint(x: geo.size.width / 2, y: geo.size.height))
                }
                .stroke(color, style: StrokeStyle(lineWidth: geo.size.width, dash: [1.5, 2]))
            }
        }
    }
}
