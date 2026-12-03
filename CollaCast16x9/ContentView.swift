import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var controller: AirPlayCastController
    @ObservedObject private var directClient = DirectStreamClient.shared
    @ObservedObject private var extDisplay = ExternalDisplayState.shared

    @State private var showFullCalibrationGuide = false
    @State private var showAdvancedOptions = false
    @State private var showLatencyProbeInPreview = false
    @State private var probeNow = Date()

    private let probeTimer = Timer.publish(every: 0.016, on: .main, in: .common).autoconnect()

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    statusBanner
                    classroomLaunchCard
                    livePreviewCard
                    advancedDrawer
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("CollaCast 16:9")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showFullCalibrationGuide = true
                    } label: {
                        Label("ضبط الإطار", systemImage: "aspectratio")
                    }
                }
            }
            .fullScreenCover(isPresented: $showFullCalibrationGuide) {
                CalibrationGuideOverlay(config: $controller.config, isPresented: $showFullCalibrationGuide)
            }
            .onReceive(probeTimer) { date in
                if showLatencyProbeInPreview {
                    probeNow = date
                }
            }
        }
        .environment(\.layoutDirection, .rightToLeft)
    }

    private var statusBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: statusIcon)
                .font(.system(size: 30))
                .foregroundStyle(statusColor)

            VStack(alignment: .leading, spacing: 2) {
                Text(statusTitle)
                    .font(.subheadline.bold())
                Text(statusHeadline)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if controller.isExtensionActive {
                Button(role: .destructive) {
                    Task { await controller.stopBroadcastFromApp() }
                } label: {
                    Label("إنهاء البث", systemImage: "stop.circle.fill")
                        .font(.caption.bold())
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    private var statusIcon: String {
        if extDisplay.isConnected && controller.isExtensionActive {
            return "rectangle.connected.to.line.below"
        } else if controller.isAirPlayActive {
            return "airplayvideo.circle.fill"
        } else if controller.isExtensionActive {
            return "dot.radiowaves.left.and.right"
        } else {
            return "rectangle.inset.filled.and.person.filled"
        }
    }

    private var statusColor: Color {
        if extDisplay.isConnected && controller.isExtensionActive { return .green }
        if controller.isAirPlayActive { return .green }
        if controller.isExtensionActive { return .orange }
        return .blue
    }

    private var statusTitle: String {
        if extDisplay.isConnected {
            return "وضع المرآة الفوري 16:9 نشط (\(extDisplay.screenSizeDescription))"
        } else if controller.isAirPlayActive {
            return "وضع AirPlay بالخلفية (LL-HLS) نشط"
        }
        return "عرض CollaNote الأصلي 16:9 عبر AirPlay"
    }

    private var statusHeadline: String {
        if extDisplay.isConnected && controller.isExtensionActive {
            return String(format: "استجابة فورية (داخل الآيباد %.0fms | %.0ffps) — ضع CollaNote أعلى الشاشة واترك CollaCast شريطًا بالأسفل.", directClient.pipelineLatencyMs, directClient.directFPS)
        } else if controller.isAirPlayActive {
            return "يعمل حتى عند فتح CollaNote بملء الشاشة أو التنقل بين التطبيقات (~1.5s تأخير LL-HLS)."
        } else if controller.isExtensionActive {
            return "لأسرع استجابة للقلم: فعّل انعكاس الشاشة من مركز التحكم. وللتنقل الحر بالخلفية اضغط اختيار التلفزيون."
        } else {
            return "اضغط بدء الالتقاط ثم فعّل انعكاس الشاشة (أسرع للقلم) أو اختيار التلفزيون (للخلفية)."
        }
    }

    private var classroomLaunchCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                launchActionBox(
                    number: "1",
                    title: "بدء الالتقاط",
                    subtitle: "اختر CollaCast 16:9 Broadcast"
                ) {
                    BroadcastPickerButton()
                        .frame(width: 50, height: 50)
                        .background(controller.isExtensionActive ? Color.green : Color.blue, in: Circle())
                }

                launchActionBox(
                    number: "2",
                    title: "اختيار التلفزيون",
                    subtitle: "AirPlay بالخلفية (أو انعكاس الشاشة أسرع)"
                ) {
                    AirPlayRoutePickerButton()
                        .frame(width: 50, height: 50)
                        .background((controller.isAirPlayActive || extDisplay.isConnected) ? Color.green : Color.indigo, in: Circle())
                }
            }

            HStack(spacing: 8) {
                Image(systemName: "pencil.and.outline")
                    .foregroundStyle(.teal)
                Text("ضع CollaNote بأعلى الشاشة (16:9) ودع هذا التطبيق بالأسفل في Windowed Apps لأقل تأخير.")
                    .font(.caption)
                Spacer()
                Button("دليل الإطار") {
                    showFullCalibrationGuide = true
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
            .padding(10)
            .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    private func launchActionBox<ActionView: View>(
        number: String,
        title: String,
        subtitle: String,
        @ViewBuilder action: () -> ActionView
    ) -> some View {
        VStack(spacing: 6) {
            Text("الخطوة \(number)")
                .font(.caption2.bold())
                .foregroundStyle(.secondary)
            action()
            Text(title)
                .font(.subheadline.bold())
            Text(subtitle)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(10)
        .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    }

    private var livePreviewCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("معاينة ما يظهر على التلفزيون (16:9)")
                    .font(.subheadline.bold())
                Spacer()
                if controller.isExtensionActive {
                    Picker("الاتجاه", selection: $controller.config.orientationMode) {
                        ForEach(CropConfiguration.OrientationMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .pickerStyle(.menu)
                    .controlSize(.mini)
                }
            }

            ZStack(alignment: .topTrailing) {
                Group {
                    if directClient.isReceivingFrames {
                        DirectSampleDisplayView()
                    } else {
                        AirPlayPlayerPreview(player: controller.player)
                    }
                }
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .frame(maxHeight: 330)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay {
                    if !controller.isExtensionActive {
                        VStack(spacing: 6) {
                            Image(systemName: "tv")
                                .font(.title)
                                .foregroundStyle(.secondary)
                            Text("ستظهر هنا المعاينة الفورية (60fps) عند بدء الالتقاط")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke((controller.isAirPlayActive || extDisplay.isConnected) ? Color.green : Color.secondary.opacity(0.25), lineWidth: 2)
                )

                if showLatencyProbeInPreview {
                    Text(probeClockString(probeNow))
                        .font(.title3.monospaced().bold())
                        .foregroundColor(.yellow)
                        .padding(6)
                        .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 8))
                        .padding(8)
                }
            }

            if let snap = controller.status, controller.isExtensionActive {
                Text(String(
                    format: "المعالجة %.1fms | الترميز %.1fms | داخل التطبيق %.1fms | %.0f FPS | %dx%d -> %dx%d | ذاكرة %dMB",
                    snap.cropAvgMs,
                    snap.encodeAvgMs,
                    directClient.pipelineLatencyMs,
                    max(directClient.directFPS, snap.measuredFPS),
                    snap.inputWidth,
                    snap.inputHeight,
                    snap.outputWidth,
                    snap.outputHeight,
                    snap.freeMemoryMB
                ))
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
            }

            if let err = controller.errorMessage {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    private var advancedDrawer: some View {
        DisclosureGroup("خيارات متقدمة وضبط الدقة والتأخير", isExpanded: $showAdvancedOptions) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Button("أعلى الشاشة (بدون شريط الحالة)") {
                        controller.applyPresetTopBand()
                    }
                    .buttonStyle(.bordered)

                    Button("المنتصف") {
                        controller.applyPresetCenterBand()
                    }
                    .buttonStyle(.bordered)

                    Button("الأسفل") {
                        controller.applyPresetBottomBand()
                    }
                    .buttonStyle(.bordered)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("الموضع العمودي: \(Int(controller.config.normalizedY * 100))%")
                        .font(.caption)
                    Slider(value: $controller.config.normalizedY, in: 0.0...1.0)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("عرض نافذة القص: \(Int(controller.config.normalizedWidth * 100))%")
                        .font(.caption)
                    Slider(value: $controller.config.normalizedWidth, in: 0.5...1.0)
                }

                Picker("الدقة", selection: $controller.config.resolutionPreset) {
                    Text("1080p أوضح للكتابة").tag(CropConfiguration.ResolutionPreset.p1080)
                    Text("720p للشبكة المزدحمة").tag(CropConfiguration.ResolutionPreset.p720)
                }
                .pickerStyle(.segmented)

                Picker("نمط البث (LL-HLS)", selection: $controller.selectedProfile) {
                    ForEach(AirPlayCastController.LatencyProfile.allCases) { profile in
                        Text(profile.label).tag(profile)
                    }
                }
                .pickerStyle(.segmented)

                Picker("اتجاه الصورة", selection: $controller.config.orientationMode) {
                    ForEach(CropConfiguration.OrientationMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                Toggle("إظهار مؤقت قياس التأخير على التلفزيون والمعاينة", isOn: Binding(
                    get: { showLatencyProbeInPreview },
                    set: { val in
                        showLatencyProbeInPreview = val
                        extDisplay.showLatencyProbeOverlay = val
                    }
                ))
                .font(.caption)

                if let snap = controller.status {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("IP: \(snap.lanIPv4 ?? "-") | قص: \(snap.cropRectDescription) | اتجاه خام: \(snap.rawOrientation) | أجزاء LL-HLS: \(snap.partsGenerated) | صوت: \(snap.audioBuffersReceived)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                        if let url = controller.streamURLString {
                            Text(url)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
            .padding(.top, 8)
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    private func probeClockString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter.string(from: date)
    }
}
