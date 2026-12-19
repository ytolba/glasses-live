import AVKit
import SwiftUI

/// All recorded sessions, newest first.
struct ClipsView: View {
  @EnvironmentObject private var library: ClipLibrary
  @Environment(\.dismiss) private var dismiss

  private let columns = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]

  var body: some View {
    NavigationStack {
      ScrollView {
        if library.clips.isEmpty {
          VStack(spacing: 14) {
            Image(systemName: "film.stack")
              .font(.system(size: 44, weight: .semibold))
              .foregroundStyle(Brand.gradient)
            Text("No clips yet").font(.rounded(22, .bold))
            Text("Go live and every session is recorded here with your voice, the AI's voice and captions. Turn that off in Settings.")
              .font(.rounded(15, .medium))
              .foregroundStyle(.white.opacity(0.6))
              .multilineTextAlignment(.center)
          }
          .padding(40)
          .padding(.top, 80)
        } else {
          LazyVGrid(columns: columns, spacing: 14) {
            ForEach(library.clips) { clip in
              NavigationLink(value: clip) { ClipCard(clip: clip) }
                .buttonStyle(PressScale())
                .contextMenu {
                  ShareLink(item: clip.url) { Label("Share", systemImage: "square.and.arrow.up") }
                  Button(role: .destructive) { library.delete(clip) } label: { Label("Delete", systemImage: "trash") }
                }
            }
          }
          .padding(16)
        }
      }
      .background(Brand.ink.ignoresSafeArea())
      .navigationTitle("Clips")
      .navigationDestination(for: Clip.self) { ClipDetailView(clip: $0) }
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          Button("Done") { dismiss() }.fontWeight(.semibold)
        }
      }
      .refreshable { library.reload() }
    }
  }
}

struct ClipCard: View {
  let clip: Clip

  var body: some View {
    ClipThumb(clip: clip, corner: 22)
      .aspectRatio(9 / 16, contentMode: .fit)
      .overlay {
        LinearGradient(
          stops: [.init(color: .clear, location: 0.4), .init(color: .black.opacity(0.75), location: 0.7), .init(color: .black.opacity(0.95), location: 1)],
          startPoint: .top, endPoint: .bottom)
          .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
      }
      .overlay(alignment: .topTrailing) {
        Text(clip.durationText)
          .font(.system(size: 12, weight: .bold, design: .monospaced))
          .padding(.horizontal, 8).padding(.vertical, 4)
          .glass(Capsule())
          .padding(10)
      }
      .overlay(alignment: .bottomLeading) {
        VStack(alignment: .leading, spacing: 4) {
          Text(clip.title)
            .font(.rounded(15, .bold))
            .lineLimit(2)
            .multilineTextAlignment(.leading)
          Text(clip.subtitle)
            .lineLimit(1)
            .font(.rounded(11, .semibold))
          .foregroundStyle(.white.opacity(0.65))
        }
        .padding(12)
      }
      .overlay(
        RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.white.opacity(0.08), lineWidth: 1)
      )
  }
}

/// One clip: the player, sharing, and its moments.
struct ClipDetailView: View {
  @EnvironmentObject private var library: ClipLibrary
  @Environment(\.dismiss) private var dismiss
  let clip: Clip
  var closable = false

  @State private var player = AVPlayer()
  @State private var exporting: Moment.ID?
  @State private var shareItem: ShareItem?
  @State private var notice: String?
  @State private var savingToPhotos = false
  @State private var confirmDelete = false

  var body: some View {
    ScrollView {
      VStack(spacing: 18) {
        VideoPlayer(player: player)
          .frame(width: 288, height: 512)
          .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
          .overlay(RoundedRectangle(cornerRadius: 28, style: .continuous).strokeBorder(.white.opacity(0.1)))
          .shadow(color: Brand.violet.opacity(0.35), radius: 30, y: 10)
          .padding(.top, 8)

        VStack(spacing: 4) {
          Text(clip.title).font(.rounded(20, .bold)).multilineTextAlignment(.center).lineLimit(2)
          Text("\(clip.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(clip.durationText)")
            .font(.rounded(13, .medium))
            .foregroundStyle(.white.opacity(0.6))
        }
        .padding(.horizontal)

        actions

        if !clip.moments.isEmpty {
          VStack(alignment: .leading, spacing: 10) {
            Text("Moments")
              .font(.rounded(13, .heavy)).kerning(1)
              .foregroundStyle(.white.opacity(0.55))
              .textCase(.uppercase)
              .padding(.horizontal, 4)
            ForEach(clip.moments) { moment in
              momentRow(moment)
            }
          }
          .padding(.horizontal, 16)
        }
      }
      .padding(.bottom, 40)
    }
    .background(Brand.ink.ignoresSafeArea())
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      if closable {
        ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() }.fontWeight(.semibold) }
      }
    }
    .overlay(alignment: .top) {
      if let notice {
        Text(notice)
          .font(.rounded(14, .bold))
          .padding(.horizontal, 16).padding(.vertical, 10)
          .glass(Capsule())
          .transition(.move(edge: .top).combined(with: .opacity))
          .padding(.top, 6)
      }
    }
    .animation(.spring, value: notice)
    .sheet(item: $shareItem) { item in ShareSheet(items: [item.url]).presentationDetents([.medium, .large]) }
    .confirmationDialog("Delete this clip?", isPresented: $confirmDelete, titleVisibility: .visible) {
      Button("Delete clip", role: .destructive) {
        player.pause()
        library.delete(clip)
        dismiss()
      }
    } message: {
      Text("It's removed from this phone. Copies you saved to Photos or shared stay.")
    }
    .onAppear {
      player.replaceCurrentItem(with: AVPlayerItem(url: clip.url))
      player.play()
    }
    .onDisappear { player.pause() }
  }

  private var actions: some View {
    HStack(spacing: 10) {
      ShareLink(item: clip.url) {
        actionLabel("Share", "square.and.arrow.up", filled: true)
      }
      Button {
        Task { await save(clip.url) }
      } label: {
        actionLabel(savingToPhotos ? "Saving…" : "Save", "photo.on.rectangle.angled", filled: false)
      }
      .disabled(savingToPhotos)
      Button { confirmDelete = true } label: {
        Image(systemName: "trash")
          .font(.system(size: 16, weight: .semibold))
          .frame(width: 50, height: 50)
          .glass(Circle(), interactive: true)
      }
      .accessibilityLabel("Delete clip")
    }
    .buttonStyle(PressScale())
    .padding(.horizontal, 16)
  }

  private func actionLabel(_ title: String, _ icon: String, filled: Bool) -> some View {
    Label(title, systemImage: icon)
      .font(.rounded(16, .bold))
      .foregroundStyle(filled ? .black : .white)
      .frame(maxWidth: .infinity)
      .frame(height: 50)
      .background { if filled { Capsule().fill(.white) } }
      .glass(Capsule(), interactive: true)
  }

  private func momentRow(_ moment: Moment) -> some View {
    HStack(alignment: .top, spacing: 12) {
      Button {
        player.seek(to: CMTime(seconds: max(0, moment.start - 0.4), preferredTimescale: 600))
        player.play()
      } label: {
        VStack(spacing: 4) {
          Image(systemName: "play.fill").font(.system(size: 14, weight: .bold))
          Text(Clip.format(moment.start)).font(.system(size: 11, weight: .semibold, design: .monospaced))
        }
        .frame(width: 52, height: 52)
        .background(.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
      }
      .accessibilityLabel("Play from \(Clip.format(moment.start))")

      VStack(alignment: .leading, spacing: 5) {
        if let question = moment.question {
          Text(question).font(.rounded(15, .bold)).lineLimit(2)
        }
        if let answer = moment.answer {
          Text(answer).font(.rounded(14, .medium)).foregroundStyle(.white.opacity(0.65)).lineLimit(3)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)

      Button {
        Task { await share(moment) }
      } label: {
        Group {
          if exporting == moment.id {
            ProgressView().tint(.white)
          } else {
            Image(systemName: "square.and.arrow.up").font(.system(size: 15, weight: .semibold))
          }
        }
        .frame(width: 40, height: 40)
        .glass(Circle(), interactive: true)
      }
      .disabled(exporting != nil)
      .accessibilityLabel("Share this moment")
    }
    .padding(12)
    .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.white.opacity(0.07)))
  }

  private func share(_ moment: Moment) async {
    exporting = moment.id
    defer { exporting = nil }
    do {
      let url = try await library.exportMoment(moment, of: clip)
      shareItem = ShareItem(url: url)
    } catch {
      flash(error.localizedDescription)
    }
  }

  private func save(_ url: URL) async {
    savingToPhotos = true
    defer { savingToPhotos = false }
    do {
      try await library.saveToPhotos(url)
      flash("Saved to Photos")
    } catch {
      flash(error.localizedDescription)
    }
  }

  private func flash(_ text: String) {
    notice = text
    Task {
      try? await Task.sleep(for: .seconds(2.5))
      if notice == text { notice = nil }
    }
  }
}

struct ShareItem: Identifiable {
  let url: URL
  var id: String { url.path }
}

struct ShareSheet: UIViewControllerRepresentable {
  let items: [Any]
  func makeUIViewController(context: Context) -> UIActivityViewController {
    UIActivityViewController(activityItems: items, applicationActivities: nil)
  }
  func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
