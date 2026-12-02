import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var controller: AirPlayCastController
    @State private var showFullCalibrationGuide = false
    @State private var showLatencyProbeInPreview = false
    @State private var probeNow = Date()

    private let probeTimer = Timer.publish(every: 0.033, on: .main, in: .common).autoconnect()

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    headerBanner
                    quickThreeStepsCard
                    livePreviewCard
                    calibrationControlsCard
                    privacyAndDiagnosticsCard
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
                        Label("دليل محاذاة 16:9", systemImage: "aspectratio")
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

    private var headerBanner: some View {
        HStack(spacing: 14) {
            Image(systemName: controller.isAirPlayActive ? "airplayvideo.circle.fill" : "rectangle.inset.filled.and.person.filled")
                .font(.system(size: 36))
                .foregroundStyle(controller.isAirPlayActive ? .green : .blue)

            VStack(alignment: .leading, spacing: 4) {
                Text("عرض CollaNote الأصلي بنسبة 16:9 عبر AirPlay")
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

    private var statusHeadline: String {
        if controller.isAirPlayActive {
            return "البث نشط على التلفزيون عبر AirPlay — افتح CollaNote الآن واكتب بـ Apple Pencil."
        } else if controller.isExtensionActive {
            return "التقاط الشاشة يعمل محليًا. اختر التلفزيون من زر AirPlay أدناه."
        } else {
            return "جاهز — اضغط بدء الالتقاط ثم اختر التلفزيون."
        }
    }

    private var quickThreeStepsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("خطوات التشغيل اليومية")
                .font(.title3.bold())

            HStack(spacing: 16) {
                stepActionBox(
                    number: "1",
                    title: "بدء التقاط الشاشة",
                    subtitle: "اختر CollaCast 16:9 Broadcast"
                ) {
                    BroadcastPickerButton()
                        .frame(width: 56, height: 56)
                        .background(Color.blue, in: Circle())
                }

                stepActionBox(
                    number: "2",
                    title: "اختيار التلفزيون (AirPlay)",
                    subtitle: "يبث 16:9 بالخلفية عند فتح CollaNote"
                ) {
                    AirPlayRoutePickerButton()
                        .frame(width: 56, height: 56)
                        .background(controller.isAirPlayActive ? Color.green : Color.indigo, in: Circle())
                }

                stepActionBox(
                    number: "3",
                    title: "افتح CollaNote بنسبة 16:9",
                    subtitle: "استخدم Windowed Apps لمطابقة الإطار"
                ) {
                    Button {
                        showFullCalibrationGuide = true
                    } label: {
                        Image(systemName: "rectangle.arrowtriangle.2.outward")
                            .font(.title2)
                            .foregroundColor(.white)
                            .frame(width: 56, height: 56)
                            .background(Color.teal, in: Circle())
                    }
                }
            }
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
    }

    private func stepActionBox<ActionView: View>(
        number: String,
        title: String,
        subtitle: String,
        @ViewBuilder action: () -> ActionView
    ) -> some View {
        VStack(spacing: 10) {
            Text("الخطوة \(number)")
                .font(.caption.bold())
                .foregroundStyle(.secondary)
            action()
            Text(title)
                .font(.subheadline.bold())
                .multilineTextAlignment(.center)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(12)
        .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    }

    private var livePreviewCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("معاينة الإطار الناتج (16:9 حقيقي)")
                    .font(.headline)
                Spacer()
                Toggle("مؤقت قياس التأخير", isOn: $showLatencyProbeInPreview)
                    .toggleStyle(.button)
                    .font(.caption)
                Button("إعادة ربط") {
                    controller.reconnectPlayer()
                }
                .buttonStyle(.bordered)
                .font(.caption)
            }

            ZStack(alignment: .topTrailing) {
                AirPlayPlayerPreview(player: controller.player)
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(controller.isAirPlayActive ? Color.green : Color.secondary.opacity(0.3), lineWidth: 2)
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

            if let url = controller.streamURLString {
                Text("رابط HLS المحلي على الشبكة: \(url)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
    }

    private var calibrationControlsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("معايرة قص 16:9 وزمن التأخير (دون تمديد أو قص المحتوى)")
                .font(.headline)

            HStack(spacing: 10) {
                Button("أعلى الشاشة (الموصى به لـ CollaNote)") {
                    controller.applyPresetTopBand()
                }
                .buttonStyle(.bordered)

                Button("المنتصف 16:9") {
                    controller.applyPresetCenterBand()
                }
                .buttonStyle(.bordered)

                Button("أسفل الشاشة 16:9") {
                    controller.applyPresetBottomBand()
                }
                .buttonStyle(.bordered)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("الموضع العمودي لإطار 16:9: \(Int(controller.config.normalizedY * 100))%")
                    .font(.subheadline)
                Slider(value: $controller.config.normalizedY, in: 0.0...1.0)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("عرض نافذة CollaNote على الشاشة: \(Int(controller.config.normalizedWidth * 100))%")
                    .font(.subheadline)
                Slider(value: $controller.config.normalizedWidth, in: 0.5...1.0)
            }

            Picker("الدقة المستهدفة", selection: $controller.config.resolutionPreset) {
                Text("1080p (1920×1080) — أوضح للكتابة").tag(CropConfiguration.ResolutionPreset.p1080)
                Text("720p (1280×720) — أخف للشبكة").tag(CropConfiguration.ResolutionPreset.p720)
            }
            .pickerStyle(.segmented)

            Picker("نمط زمن التأخير", selection: $controller.selectedProfile) {
                ForEach(AirPlayCastController.LatencyProfile.allCases) { profile in
                    Text(profile.label).tag(profile)
                }
            }
            .pickerStyle(.segmented)
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
    }

    private var privacyAndDiagnosticsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("حماية الخصوصية والتشخيص المحلي (صفر خوادم خارجية)")
                .font(.headline)

            Picker("إيقاف الالتقاط تلقائيًا بعد", selection: $controller.autoStopMinutes) {
                Text("إيقاف يدوي فقط").tag(0)
                Text("45 دقيقة").tag(45)
                Text("60 دقيقة").tag(60)
                Text("90 دقيقة").tag(90)
                Text("120 دقيقة").tag(120)
            }
            .pickerStyle(.segmented)

            if let remaining = controller.remainingAutoStopSeconds {
                Text("الإيقاف التلقائي بعد: \(remaining / 60) د \(remaining % 60) ث")
                    .font(.caption.monospaced())
                    .foregroundStyle(.orange)
            }

            if let snap = controller.status {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                    GridRow {
                        Text("IP الآيباد المحلي:")
                            .foregroundStyle(.secondary)
                        Text(snap.lanIPv4 ?? "غير متصل بـ Wi-Fi")
                            .font(.body.monospaced())
                    }
                    GridRow {
                        Text("المصدر -> الإخراج:")
                            .foregroundStyle(.secondary)
                        Text("\(snap.inputWidth)×\(snap.inputHeight) -> \(snap.outputWidth)×\(snap.outputHeight)")
                            .font(.body.monospaced())
                    }
                    GridRow {
                        Text("نطاق القص 16:9:")
                            .foregroundStyle(.secondary)
                        Text(snap.cropRectDescription)
                            .font(.body.monospaced())
                    }
                    GridRow {
                        Text("المقاطع / الإطارات / إعادة الربط:")
                            .foregroundStyle(.secondary)
                        Text("مقاطع: \(snap.segmentsGenerated) | معالج: \(snap.framesProcessed) | متجاوز: \(snap.framesDropped) | ربط: \(controller.reconnectCount)")
                            .font(.body.monospaced())
                    }
                    GridRow {
                        Text("مدة المقطع الأخير:")
                            .foregroundStyle(.secondary)
                        Text(String(format: "%.2f ثانية", snap.lastSegmentDuration))
                            .font(.body.monospaced())
                    }
                }
            } else {
                Text("لم يبدأ الالتقاط بعد. جميع البيانات تُعالج محليًا داخل الآيباد فقط.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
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

    private func probeClockString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter.string(from: date)
    }
}
