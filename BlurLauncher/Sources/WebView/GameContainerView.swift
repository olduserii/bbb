import AVFoundation
import SwiftUI
import UIKit

struct GameContainerView: View {
    let gameURL: URL
    let settings: AppSettings
    let logStore: LogStore
    let onExit: () -> Void

    @State private var reloadToken = UUID()
    @State private var isLoading = true
    @State private var isMenuOpen = false
    @State private var isShowingConsole = false

    @State private var buttonPosition: CGPoint?
    @State private var dragStartPosition: CGPoint?
    @State private var buttonOpacity: Double = 0.88
    @State private var fadeTask: Task<Void, Never>?

    private let buttonDiameter: CGFloat = 44

    var body: some View {
        GeometryReader { geometry in
            let bounds = geometry.size
            let activePosition = clampedPosition(
                buttonPosition ?? defaultButtonPosition(in: bounds),
                in: bounds
            )

            ZStack {
                Color.black
                    .ignoresSafeArea()

                GameWebView(
                    url: gameURL,
                    reloadToken: reloadToken,
                    logStore: logStore
                ) { loading in
                    isLoading = loading
                }
                .ignoresSafeArea(settings.ignoreSafeArea ? .all : [], edges: .all)

                if isLoading {
                    VStack(spacing: 12) {
                        ProgressView()
                            .tint(.white)
                            .scaleEffect(1.2)
                        Text("Загрузка игры...")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white.opacity(0.85))
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .allowsHitTesting(false)
                }

                if isMenuOpen {
                    Color.black.opacity(0.45)
                        .ignoresSafeArea()
                        .onTapGesture {
                            withAnimation(.easeOut(duration: 0.2)) {
                                isMenuOpen = false
                            }
                            scheduleButtonAutoFade()
                        }

                    floatingOverlayMenu
                        .transition(.scale(scale: 0.92).combined(with: .opacity))
                }

                floatingHandleButton
                    .position(activePosition)
                    .gesture(
                        DragGesture(minimumDistance: 4)
                            .onChanged { value in
                                cancelAutoFadeAndBrighten()
                                if dragStartPosition == nil {
                                    dragStartPosition = activePosition
                                }
                                let origin = dragStartPosition ?? activePosition
                                let proposed = CGPoint(
                                    x: origin.x + value.translation.width,
                                    y: origin.y + value.translation.height
                                )
                                buttonPosition = clampedPosition(proposed, in: bounds)
                            }
                            .onEnded { _ in
                                dragStartPosition = nil
                                scheduleButtonAutoFade()
                            }
                    )
            }
            .onChange(of: bounds) { _, newBounds in
                if let current = buttonPosition {
                    buttonPosition = clampedPosition(current, in: newBounds)
                }
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .defersSystemGestures(on: .all)
        .sheet(isPresented: $isShowingConsole) {
            LogConsoleView(logStore: logStore)
        }
        .onAppear {
            activateGameEnvironment()
            scheduleButtonAutoFade()
        }
        .onDisappear {
            fadeTask?.cancel()
            deactivateGameEnvironment()
        }
    }

    private var floatingHandleButton: some View {
        Button {
            cancelAutoFadeAndBrighten()
            withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                isMenuOpen.toggle()
            }
            if !isMenuOpen {
                scheduleButtonAutoFade()
            }
        } label: {
            ZStack(alignment: .topTrailing) {
                Circle()
                    .fill(.ultraThinMaterial)
                    .overlay(
                        Circle()
                            .strokeBorder(.white.opacity(0.28), lineWidth: 1)
                    )
                    .frame(width: buttonDiameter, height: buttonDiameter)
                    .overlay(
                        Image(systemName: isMenuOpen ? "xmark" : "slider.horizontal.3")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.white)
                    )
                    .shadow(color: .black.opacity(0.35), radius: 6, y: 2)

                if logStore.errorCount > 0 && !isMenuOpen {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 10, height: 10)
                        .offset(x: 2, y: -2)
                }
            }
        }
        .buttonStyle(.plain)
        .opacity(isMenuOpen ? 0.96 : buttonOpacity)
        .accessibilityLabel("Меню BlurLauncher")
    }

    private var floatingOverlayMenu: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("BlurLauncher", systemImage: "gamecontroller.fill")
                    .font(.headline)
                    .foregroundStyle(.white)
                Spacer()
                Button {
                    withAnimation(.easeOut(duration: 0.2)) {
                        isMenuOpen = false
                    }
                    scheduleButtonAutoFade()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.white.opacity(0.7))
                }
                .buttonStyle(.plain)
            }

            Divider()
                .overlay(.white.opacity(0.2))

            Button {
                withAnimation(.easeOut(duration: 0.2)) {
                    isMenuOpen = false
                }
                reloadToken = UUID()
                scheduleButtonAutoFade()
            } label: {
                menuRow(title: "Перезагрузить игру", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.plain)

            Toggle(isOn: Binding(
                get: { settings.ignoreSafeArea },
                set: { settings.ignoreSafeArea = $0 }
            )) {
                Label("Игнорировать Safe Area", systemImage: "rectangle.inset.filled")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
            }
            .tint(.accentColor)

            Button {
                isMenuOpen = false
                isShowingConsole = true
            } label: {
                HStack {
                    menuRow(title: "Консоль логов", systemImage: "terminal")
                    Spacer()
                    if logStore.errorCount > 0 {
                        Text("\(logStore.errorCount)")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(Color.red, in: Capsule())
                    }
                }
            }
            .buttonStyle(.plain)

            Divider()
                .overlay(.white.opacity(0.2))

            Button {
                isMenuOpen = false
                onExit()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "rectangle.portrait.and.arrow.right")
                        .frame(width: 22)
                    Text("Выйти в лаунчер")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                }
                .foregroundStyle(.red)
                .padding(.vertical, 6)
            }
            .buttonStyle(.plain)
        }
        .padding(18)
        .frame(maxWidth: 300)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(.white.opacity(0.2), lineWidth: 1)
        )
        .environment(\.colorScheme, .dark)
        .shadow(color: .black.opacity(0.5), radius: 20, y: 8)
    }

    private func menuRow(title: String, systemImage: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: systemImage)
                .frame(width: 22)
            Text(title)
                .font(.subheadline.weight(.medium))
            Spacer()
        }
        .foregroundStyle(.white)
        .padding(.vertical, 6)
    }

    private func defaultButtonPosition(in size: CGSize) -> CGPoint {
        CGPoint(
            x: max(buttonDiameter, size.width - 34),
            y: max(buttonDiameter + 20, 74)
        )
    }

    private func clampedPosition(_ point: CGPoint, in size: CGSize) -> CGPoint {
        let padding = buttonDiameter / 2 + 12
        let minX = min(padding, size.width / 2)
        let maxX = max(minX, size.width - padding)
        let minY = min(padding, size.height / 2)
        let maxY = max(minY, size.height - padding)

        return CGPoint(
            x: min(max(point.x, minX), maxX),
            y: min(max(point.y, minY), maxY)
        )
    }

    private func cancelAutoFadeAndBrighten() {
        fadeTask?.cancel()
        withAnimation(.easeOut(duration: 0.15)) {
            buttonOpacity = 0.92
        }
    }

    private func scheduleButtonAutoFade() {
        fadeTask?.cancel()
        fadeTask = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.45)) {
                buttonOpacity = 0.22
            }
        }
    }

    private func activateGameEnvironment() {
        UIApplication.shared.isIdleTimerDisabled = true

        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)
        } catch {
            logStore.append(
                level: .warning,
                source: .system,
                message: "Не удалось активировать AVAudioSession (.playback): \(error.localizedDescription)"
            )
        }
    }

    private func deactivateGameEnvironment() {
        UIApplication.shared.isIdleTimerDisabled = false

        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }
}
