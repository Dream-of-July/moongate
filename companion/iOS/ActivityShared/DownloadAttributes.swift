import ActivityKit
import SwiftUI

struct DownloadAttributes: ActivityAttributes {
    struct Row: Codable, Hashable {
        let title: String
        let step: String
        let percent: Int?
        let device: String
        var cover: Data?
    }
    struct ContentState: Codable, Hashable {
        var count: Int
        var percent: Int?
        var step: String
        var rows: [Row]? = nil
        var visible: [Row] {
            rows ?? [Row(title:"月之门",step:step,percent:percent,device:"laptopcomputer")]
        }
    }
}

struct TaskDeviceMark: View {
    let device: String
    var small = false
    var body: some View {
        Image(systemName:device)
            .font(.system(size:small ? 9 : 11,weight:.semibold))
            .foregroundStyle(.white)
            .frame(width:small ? 16 : 20,height:small ? 16 : 20)
            .background(.black.opacity(0.62),in:Circle())
            .padding(3)
            .accessibilityHidden(true)
    }
}

struct TaskCover: View {
    let row: DownloadAttributes.Row
    var compact = false
    var body: some View {
        Color.white.opacity(0.13)
            .frame(width:compact ? 25 : 66,height:compact ? 22 : 39)
            .overlay {
                if let bytes = row.cover, let image = UIImage(data:bytes) {
                    Image(uiImage:image).resizable().scaledToFill().privacySensitive()
                } else {
                    Image(systemName:compact ? row.device : "film").foregroundStyle(.secondary)
                }
            }
            .clipShape(.rect(cornerRadius:compact ? 5 : 7))
            .overlay(alignment:.bottomTrailing) {
                if !compact { TaskDeviceMark(device:row.device,small:true) }
            }
            .accessibilityHidden(true)
    }
}

struct ActivityRing: View {
    let percent: Int?
    let step: String
    var size: CGFloat = 28
    private var icon: String {
        guard percent != nil else { return "clock" }
        switch step {
        case "下载中", "下载模型": return "arrow.down"
        case "转写中": return "waveform"
        case "翻译字幕", "翻译画面": return "translate"
        default: return "gearshape"
        }
    }
    var body: some View {
        ZStack {
            Circle().stroke(.white.opacity(0.21),lineWidth:2.5)
            if let percent {
                Circle().trim(from:0,to:CGFloat(percent)/100)
                    .stroke(.white,style:StrokeStyle(lineWidth:2.5,lineCap:.round)).rotationEffect(.degrees(-90))
            }
            Image(systemName:icon)
                .font(.system(size:size*0.43,weight:.semibold))
        }.frame(width:size,height:size).accessibilityHidden(true)
    }
}

struct IslandRows: View {
    let state: DownloadAttributes.ContentState
    let stale: Bool
    var body: some View {
        let rows = state.visible
        VStack(spacing:10) {
            ForEach(Array(rows.enumerated()),id:\.offset) { index,row in
                HStack(spacing:10) {
                    TaskCover(row:row)
                    VStack(alignment:.leading,spacing:2) {
                        Text(row.title).font(.subheadline.weight(.semibold)).lineLimit(1).privacySensitive()
                        HStack(spacing:4) {
                            Text(stale ? "待更新" : row.step)
                            if let p = row.percent, !stale { Text("· \(p)%").monospacedDigit() }
                            if index == rows.count-1 && state.count > rows.count { Text("另 \(state.count-rows.count) 项") }
                        }.font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }.frame(maxWidth:.infinity,alignment:.leading)
                    ActivityRing(percent:stale ? nil : row.percent,step:row.step)
                }
                .accessibilityElement(children:.combine)
                .accessibilityValue(row.device == "laptopcomputer" ? "Mac" : "本机")
            }
        }.foregroundStyle(.white)
    }
}
