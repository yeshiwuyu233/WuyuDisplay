import SwiftUI
import AVFoundation
import CoreImage

enum StreamInputMode: String, CaseIterable {
    case normal, keyboard, display

    var title: String {
        switch self {
        case .normal: "正常触控"
        case .keyboard: "仅键鼠"
        case .display: "仅显示"
        }
    }

    var symbol: String {
        switch self {
        case .normal: "hand.tap"
        case .keyboard: "keyboard"
        case .display: "eye"
        }
    }
}

struct FrozenFrameView: View {
    let image: UIImage
    let resume: () -> Void
    @State private var marks: [Mark] = []
    @State private var active: Mark?
    @State private var color = UIColor.systemRed
    @State private var export: Export?
    @State private var confirmClose = false

    private struct Export: Identifiable {
        let id = UUID()
        let image: UIImage
    }

    private struct Mark {
        let color: UIColor
        var points: [CGPoint]

        func path(size: CGSize) -> CGPath {
            let path = CGMutablePath()
            for (index, point) in points.enumerated() {
                let p = CGPoint(x: point.x * size.width, y: point.y * size.height)
                if index == 0 { path.move(to: p) }
                path.addLine(to: p)
            }
            return path
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let rect = AVMakeRect(aspectRatio: image.size, insideRect: CGRect(origin: .zero, size: proxy.size))
            ZStack(alignment: .top) {
                Color.black
                ZStack {
                    Image(uiImage: image).resizable()
                    Canvas { context, size in
                        for mark in marks + (active.map { [$0] } ?? []) {
                            context.stroke(Path(mark.path(size: size)), with: .color(Color(mark.color)),
                                           style: StrokeStyle(lineWidth: size.width * 0.003, lineCap: .round, lineJoin: .round))
                        }
                    }
                }
                .frame(width: rect.width, height: rect.height)
                .contentShape(Rectangle())
                .accessibilityIdentifier("annotationCanvas")
                .gesture(stroke(in: rect.size))
                .position(x: rect.midX, y: rect.midY)
                toolbar.padding(.top, max(14, proxy.safeAreaInsets.top))
            }
        }
        .sheet(item: $export) { item in ImageShareSheet(image: item.image) }
        .confirmationDialog("放弃本次批注？", isPresented: $confirmClose, titleVisibility: .visible) {
            Button("放弃并恢复实时画面", role: .destructive, action: resume)
            Button("继续批注", role: .cancel) {}
        }
    }

    private func stroke(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard size.width > 0, size.height > 0 else { return }
                if active == nil { active = Mark(color: color, points: []) }
                active?.points.append(CGPoint(x: value.location.x / size.width, y: value.location.y / size.height))
            }
            .onEnded { _ in
                if let active { marks.append(active) }
                active = nil
            }
    }

    private var toolbar: some View {
        HStack(spacing: 2) {
            ForEach([UIColor.systemRed, .systemYellow, .systemBlue], id: \.self) { ink in
                Button { color = ink } label: {
                    Circle().fill(Color(ink)).frame(width: 22, height: 22)
                        .overlay(Circle().strokeBorder(.primary, lineWidth: ink == color ? 2 : 0))
                        .frame(width: 40, height: 44)
                }
                .accessibilityLabel(ink == .systemRed ? "红色" : ink == .systemBlue ? "蓝色" : "黄色")
            }
            Button { _ = marks.popLast() } label: {
                Image(systemName: "arrow.uturn.backward").frame(width: 44, height: 44)
            }
            .disabled(marks.isEmpty)
            .accessibilityLabel("撤销").accessibilityIdentifier("annotationUndo")
            Button { export = Export(image: renderedImage()) } label: {
                Image(systemName: "square.and.arrow.up").frame(width: 44, height: 44)
            }
            .accessibilityLabel("保存或分享图片").accessibilityIdentifier("annotationExport")
            Button {
                if marks.isEmpty { resume() } else { confirmClose = true }
            } label: {
                Image(systemName: "play.fill").frame(width: 44, height: 44)
            }
            .accessibilityLabel("恢复实时画面").accessibilityIdentifier("annotationResume")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 6).padding(.vertical, 3)
        .modifier(StreamGlass(radius: 25))
    }

    private func renderedImage() -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: image.size, format: format).image { output in
            image.draw(at: .zero)
            let context = output.cgContext
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.setLineWidth(image.size.width * 0.003)
            for mark in marks {
                context.setStrokeColor(mark.color.cgColor)
                context.addPath(mark.path(size: image.size))
                context.strokePath()
            }
        }
    }
}

private struct ImageShareSheet: UIViewControllerRepresentable {
    let image: UIImage

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [image], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
