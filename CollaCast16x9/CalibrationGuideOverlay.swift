import SwiftUI

/// Interactive full-screen alignment guide showing the exact 16:9 zone on the iPad display.
/// Supports dragging vertically to match CollaNote's Windowed Apps / Stage Manager frame
/// and includes a live millisecond clock to measure AirPlay glass-to-glass lag.
struct CalibrationGuideOverlay: View {
    @Binding var config: CropConfiguration
    @Binding var isPresented: Bool
    @Environment(\.displayScale) private var displayScale
    @State private var showLatencyClock = true
    @State private var now = Date()
    @State private var dragStartNormalizedY: Double?

    private let timer = Timer.publish(every: 0.033, on: .main, in: .common).autoconnect()

    var body: some View {
        GeometryReader { geo in
            let rect = config.exact16x9RectTopLeft(forDisplaySize: geo.size)
            let maxMovableY = max(1.0, geo.size.height - rect.height)

            ZStack(alignment: .topLeading) {
                Color.black.opacity(0.62)
                    .ignoresSafeArea()

                // Highlighted 16:9 Target Zone (Draggable vertically)
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.cyan.opacity(0.14))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color.cyan, lineWidth: 3)
                    )
                    .frame(width: rect.width, height: rect.height)
                    .overlay(alignment: .center) {
                        VStack(spacing: 12) {
                            Text("اسحب هذا الإطار أو حاذِ نافذة CollaNote معه (16:9 حقيقي)")
                                .font(.headline)
                                .foregroundColor(.white)
                                .multilineTextAlignment(.center)

                            Text("\(Int(rect.width)) × \(Int(rect.height)) pt  |  \(Int(rect.width * displayScale)) × \(Int(rect.height * displayScale)) px")
                                .font(.caption.monospaced())
                                .foregroundColor(.cyan)

                            if showLatencyClock {
                                Text(formattedClock(now))
                                    .font(.system(size: 38, weight: .bold, design: .monospaced))
                                    .foregroundColor(.yellow)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 8)
                                    .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 10))
                            }
                        }
                        .padding()
                    }
                    .offset(x: rect.minX, y: rect.minY)
                    .gesture(
                        DragGesture()
                            .onChanged { value in
                                let base = dragStartNormalizedY ?? config.normalizedY
                                if dragStartNormalizedY == nil {
                                    dragStartNormalizedY = base
                                }
                                let deltaNorm = value.translation.height / maxMovableY
                                config.normalizedY = min(max(base + deltaNorm, 0.0), 1.0)
                            }
                            .onEnded { _ in
                                dragStartNormalizedY = nil
                            }
                    )

                // Floating control bar positioned clear of the 16:9 target
                VStack(spacing: 10) {
                    Spacer()
                    HStack(spacing: 16) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("الموضع العمودي: \(Int(config.normalizedY * 100))%")
                                .font(.caption)
                                .foregroundColor(.white)
                            Slider(value: $config.normalizedY, in: 0.0...1.0)
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text("عرض الإطار: \(Int(config.normalizedWidth * 100))%")
                                .font(.caption)
                                .foregroundColor(.white)
                            Slider(value: $config.normalizedWidth, in: 0.5...1.0)
                        }

                        Toggle("مؤقت قياس التأخير", isOn: $showLatencyClock)
                            .toggleStyle(.button)
                            .tint(.yellow)

                        Button("حفظ وإغلاق") {
                            isPresented = false
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding()
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                    .padding()
                }
            }
            .onReceive(timer) { date in
                if showLatencyClock {
                    now = date
                }
            }
        }
        .ignoresSafeArea()
    }

    private func formattedClock(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter.string(from: date)
    }
}
