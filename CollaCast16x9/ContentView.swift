import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var controller: AirPlayCastController
    @State private var showFullCalibrationGuide = false
    @State private var showAdvancedOptions = false
    @State private var showLatencyProbeInPreview = false
    @State private var probeNow = Date()

    private let probeTimer = Timer.publish(every: 0.033, on: .main, in: .common).autoconnect()

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    statusBanner
                    classroomLaunchCard
                    livePreviewCard
                    advancedDrawer
                }
                .padding()
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("CollaCast 16:9")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showFullCalibrationGuide = true
                    } label: {
                        Label("ضبط إطار CollaNote", systemImage: "aspectratio")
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
        HStack(spacing: 14) {
            Image(systemName: statusIcon)
                .font(.system(size: 36))
                .foregroundStyle(statusColor)

            VStack(alignment: .leading, spacing: 4) {
                Text("عرض CollaNote الأصلي 16:9 عبر AirPlay")
                    .font(.headline)
                Text(statusHeadline)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if controller.isExtensionActive {
                Button(role: .destructive) {
                    Task { await controller.stopBroadcastFromApp() }
                } label: {
                    Label("إنهاء البث", systemImage: "stop.circle.fill")
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
    }

    private var statusIcon: String {
        if controller.isAirPlayActive {
            return "airplayvideo.circle.fill"
        } else if controller.isExtensionActive {
            return "dot.radiowaves.left.and.right"
        } else {
            return "rectangle.inset.filled.and.person.filled"
        }
    }

    private var statusColor: Color {
        if controller.isAirPlayActive { return .green }
        if controller.isExtensionActive { return .orange }
        return .blue
    }

    private var statusHeadline: String {
        if controller.isAirPlayActive {
            return "متصل بالتلفزيون بنسبة 16:9 — افتح CollaNote الآن واكتب بـ Apple Pencil."
        } else if controller.isExtensionActive {
            return "الالتقاط يعمل الآن. اضغط زر التلفزيون أدناه واختر شاشة الفصل."
        } else {
            return "اضغط بدء الالتقاط ثم اختر التلفزيون — الباقي مضبوط تلقائيًا بأسرع استجابة."
        }
    }

    private var classroomLaunchCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 16) {
                launchActionBox(
                    number: "1",
                    title: "بدء الالتقاط",
                    subtitle: "اختر CollaCast 16:9 Broadcast"
                ) {
                    BroadcastPickerButton()
                        .frame(width: 60, height: 60)
                        .background(controller.isExtensionActive ? Color.green : Color.blue, in: Circle())
                }

                launchActionBox(
                    number: "2",
                    title: "اختيار التلفزيون",
                    subtitle: "اختر شاشة الفصل عبر AirPlay"
                ) {
                    AirPlayRoutePickerButton()
                        .frame(width: 60, height: 60)
                        .background(controller.isAirPlayActive ? Color.green : Color.indigo, in: Circle())
                }
            }

            HStack(spacing: 10) {
                Image(systemName: "pencil.and.outline")
                    .foregroundStyle(.teal)
                Text("3. افتح CollaNote واكتب بالقلم (بأعلى الشاشة ضمن Windowed Apps لتظهر نافذته كاملة 16:9).")
                    .font(.subheadline)
                Spacer()
                Button("دليل الإطار") {
                    showFullCalibrationGuide = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(12)
            .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
    }

    private func launchActionBox<ActionView: View>(
        number: String,
        title: String,
        subtitle: String,
        @ViewBuilder action: () -> ActionView
    ) -> some View {
        VStack(spacing: 8) {
            Text("الخطوة \(number)")
                .font(.caption.bold())
                .foregroundStyle(.secondary)
            action()
            Text(title)
                .font(.headline)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(14)
        .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    private var livePreviewCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("ما يظهر على التلفزيون (16:9)")
                    .font(.headline)
                Spacer()
                if controller.isExtensionActive {
                    Button("إعادة ربط") {
                        controller.reconnectPlayer()
                    }
                    .buttonStyle(.bordered)
                    .font(.caption)
                }
            }

            ZStack(alignment: .topTrailing) {
                AirPlayPlayerPreview(player: controller.player)
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay {
                        if !controller.isExtensionActive {
                            VStack(spacing: 8) {
                                Image(systemName: "tv")
                                    .font(.largeTitle)
                                    .foregroundStyle(.secondary)
                                Text("ستظهر هنا معاينة الشاشة عند بدء الالتقاط")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(controller.isAirPlayActive ? Color.green : Color.secondary.opacity(0.25), lineWidth: 2)
                    )

                if showLatencyProbeInPreview {
                    Text(probeClockString(probeNow))
                        .font(.title3.monospaced().bold())
                        .foregroundColor(.yellow)
                        .padding(8)
                        .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 8))
                        .padding(10)
                }
            }

            if let err = controller.errorMessage {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
    }

    private var advancedDrawer: some View {
        DisclosureGroup("خيارات متقدمة وضبط دقيق (اختياري)", isExpanded: $showAdvancedOptions) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Button("أعلى الشاشة (الموصى به)") {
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
                    Text("720p أخف لشبكة مزدحمة").tag(CropConfiguration.ResolutionPreset.p720)
                }
                .pickerStyle(.segmented)

                Picker("نمط البث", selection: $controller.selectedProfile) {
                    ForEach(AirPlayCastController.LatencyProfile.allCases) { profile in
                        Text(profile.label).tag(profile)
                    }
                }
                .pickerStyle(.segmented)

                Picker("إيقاف تلقائي للخصوصية", selection: $controller.autoStopMinutes) {
                    Text("يدوي").tag(0)
                    Text("60 د").tag(60)
                    Text("90 د").tag(90)
                    Text("120 د").tag(120)
                }
                .pickerStyle(.segmented)

                Toggle("إظهار ساعة قياس التأخير في المعاينة", isOn: $showLatencyProbeInPreview)
                    .font(.caption)

                if let snap = controller.status {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("IP: \(snap.lanIPv4 ?? "-") | الإخراج: \(snap.outputWidth)×\(snap.outputHeight) | أجزاء: \(snap.partsGenerated) | مقاطع: \(snap.segmentsGenerated) | إعادة ربط: \(controller.reconnectCount)")
                            .font(.caption.monospaced())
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
            .padding(.top, 10)
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
    }

    private func probeClockString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter.string(from: date)
    }
}
