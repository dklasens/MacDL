import SwiftUI

// MARK: - Speed Graph

struct SpeedGraphView: View {
    let data: [Double]
    let maxPoints: Int = 30

    var body: some View {
        GeometryReader { geo in
            let maxVal = max(data.max() ?? 1, 1)
            let w = geo.size.width
            let h = geo.size.height

            ZStack(alignment: .bottomLeading) {
                // Background grid lines
                ForEach(0..<4, id: \.self) { i in
                    let y = h * CGFloat(i) / 3
                    Path { path in
                        path.move(to: CGPoint(x: 0, y: y))
                        path.addLine(to: CGPoint(x: w, y: y))
                    }
                    .stroke(Color.gray.opacity(0.2), lineWidth: 0.5)
                }

                // Speed line
                if data.count > 1 {
                    // Filled area
                    Path { path in
                        let step = w / CGFloat(maxPoints - 1)
                        let offset = maxPoints - data.count
                        path.move(to: CGPoint(x: CGFloat(offset) * step, y: h))
                        for (i, val) in data.enumerated() {
                            let x = CGFloat(i + offset) * step
                            let y = h - (CGFloat(val / maxVal) * h)
                            path.addLine(to: CGPoint(x: x, y: y))
                        }
                        path.addLine(to: CGPoint(x: CGFloat(data.count - 1 + offset) * step, y: h))
                        path.closeSubpath()
                    }
                    .fill(
                        LinearGradient(
                            colors: [Color.blue.opacity(0.3), Color.blue.opacity(0.05)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )

                    // Line
                    Path { path in
                        let step = w / CGFloat(maxPoints - 1)
                        let offset = maxPoints - data.count
                        for (i, val) in data.enumerated() {
                            let x = CGFloat(i + offset) * step
                            let y = h - (CGFloat(val / maxVal) * h)
                            if i == 0 {
                                path.move(to: CGPoint(x: x, y: y))
                            } else {
                                path.addLine(to: CGPoint(x: x, y: y))
                            }
                        }
                    }
                    .stroke(Color.blue, lineWidth: 1.5)
                }

                // Y-axis labels
                VStack {
                    Text(formatSpeed(maxVal))
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(formatSpeed(maxVal / 2))
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("0")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                }
                .padding(.leading, 2)
            }
        }
    }

    private func formatSpeed(_ bps: Double) -> String {
        if bps >= 1_000_000_000 {
            return String(format: "%.1f GB/s", bps / 1_000_000_000)
        } else if bps >= 1_000_000 {
            return String(format: "%.0f MB/s", bps / 1_000_000)
        } else if bps >= 1_000 {
            return String(format: "%.0f KB/s", bps / 1_000)
        }
        return String(format: "%.0f B/s", bps)
    }
}

// MARK: - Content View

struct ContentView: View {
    @StateObject private var engine = DownloadEngine()
    @State private var urlString = ""
    @State private var stallTimeout: Double = 10
    @State private var threadCount: Double = 1
    @AppStorage("lastURL") private var lastURL = ""

    var body: some View {
        VStack(spacing: 16) {

            // URL input
            TextField("https://example.com/largefile.bin", text: $urlString)
                .textFieldStyle(.roundedBorder)
                .onAppear { urlString = lastURL }
                .onSubmit { if !engine.isRunning { startDownload() } }

            // Start / Stop
            HStack(spacing: 12) {
                Button(action: startDownload) {
                    Label("Start", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .controlSize(.large)
                .disabled(engine.isRunning || urlString.isEmpty)

                Button(action: { engine.stop() }) {
                    Label("Stop", systemImage: "stop.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.large)
                .disabled(!engine.isRunning)
            }

            Divider()

            // Speed graph
            VStack(alignment: .leading, spacing: 4) {
                Text("Speed (last 30s)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                SpeedGraphView(data: engine.speedHistory)
                    .frame(height: 100)
                    .background(Color(nsColor: .controlBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color.gray.opacity(0.3), lineWidth: 0.5)
                    )
            }

            Divider()

            // Stats
            VStack(alignment: .leading, spacing: 8) {
                StatRow(label: "Status", value: engine.status)
                StatRow(label: "Server IP", value: engine.serverIP)
                StatRow(label: "Speed", value: formatSpeed(engine.currentSpeed))
                StatRow(label: "Active threads", value: "\(engine.activeThreads)")
                StatRow(label: "Loop progress", value: loopProgress)
                StatRow(label: "Total downloaded", value: formatBytes(engine.totalBytesAllTime))
                StatRow(label: "Loops completed", value: "\(engine.loopCount)")
                if let err = engine.lastError {
                    StatRow(label: "Last error", value: err)
                        .foregroundStyle(.red)
                }
            }

            Divider()

            // Settings
            VStack(spacing: 10) {
                HStack {
                    Text("Threads:")
                        .frame(width: 70, alignment: .trailing)
                    Slider(value: $threadCount, in: 1...6, step: 1)
                        .labelsHidden()
                    Text("\(Int(threadCount))")
                        .monospacedDigit()
                        .frame(width: 20, alignment: .trailing)
                }
                .onChange(of: threadCount) { _, newVal in
                    engine.threadCount = Int(newVal)
                }

                HStack {
                    Text("Timeout:")
                        .frame(width: 70, alignment: .trailing)
                    Slider(value: $stallTimeout, in: 3...60)
                        .labelsHidden()
                    Text("\(Int(stallTimeout))s")
                        .monospacedDigit()
                        .frame(width: 30, alignment: .trailing)
                }
                .onChange(of: stallTimeout) { _, newVal in
                    engine.stallTimeoutSeconds = newVal
                }
            }
        }
        .padding(20)
        .frame(width: 440)
        .onDisappear {
            if engine.isRunning {
                engine.stop()
            }
        }
    }

    // MARK: - Helpers

    private func startDownload() {
        lastURL = urlString
        engine.threadCount = Int(threadCount)
        engine.start(urlString: urlString)
    }

    private var loopProgress: String {
        if engine.expectedBytes > 0 {
            let pct = Double(engine.currentLoopBytes) / Double(engine.expectedBytes) * 100
            return "\(formatBytes(engine.currentLoopBytes)) / \(formatBytes(engine.expectedBytes))  (\(String(format: "%.1f", pct))%)"
        }
        return formatBytes(engine.currentLoopBytes)
    }

    private func formatSpeed(_ bps: Double) -> String {
        if bps < 1 { return "—" }
        let megabits = bps * 8 / 1_000_000
        return "\(formatBytes(Int64(bps)))/s (\(String(format: "%.1f", megabits)) Mbps)"
    }

    private func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .binary
        return formatter.string(fromByteCount: bytes)
    }
}

struct StatRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack {
            Text(label + ":")
                .foregroundStyle(.secondary)
                .frame(width: 130, alignment: .trailing)
            Text(value)
                .monospacedDigit()
                .textSelection(.enabled)
            Spacer()
        }
    }
}
