//
//  IslandExtrasView.swift
//  Dynamic Island 2.0 extras on top of Boring Notch (GPL-3.0).
//  Xiaoyi greeting, weather with labelled city, system status.
//

import Defaults
import SwiftUI

@MainActor
final class IslandWeatherModel: ObservableObject {
    static let shared = IslandWeatherModel()
    @Published var text: String = "天气加载中…"
    private var lastFetch: Date?
    private var fetching = false

    func refreshIfNeeded() {
        if fetching { return }
        if let lastFetch, Date().timeIntervalSince(lastFetch) < 1200 { return }
        fetching = true
        let city = Defaults[.islandWeatherCity]
        Task {
            let result = await Self.fetch(city: city)
            await MainActor.run {
                self.text = result
                self.lastFetch = Date()
                self.fetching = false
            }
        }
    }

    private static func fetch(city: String) async -> String {
        // Open-Meteo geocoding + forecast, no API key. City name is always
        // labelled so a wrong-city reading can never masquerade as local.
        let encoded = city.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? city
        guard let geoURL = URL(string: "https://geocoding-api.open-meteo.com/v1/search?name=\(encoded)&count=5&language=zh&format=json"),
              let (geoData, _) = try? await URLSession.shared.data(from: geoURL),
              let geo = try? JSONSerialization.jsonObject(with: geoData) as? [String: Any],
              let results = geo["results"] as? [[String: Any]],
              let hit = results.first(where: { ($0["country_code"] as? String) == "CN" }) ?? results.first,
              let lat = hit["latitude"] as? Double,
              let lon = hit["longitude"] as? Double
        else { return "\(city) 天气获取失败" }
        let name = (hit["name"] as? String) ?? city
        guard let url = URL(string: "https://api.open-meteo.com/v1/forecast?latitude=\(lat)&longitude=\(lon)&current=temperature_2m,weather_code&timezone=auto"),
              let (data, _) = try? await URLSession.shared.data(from: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let current = obj["current"] as? [String: Any],
              let temp = current["temperature_2m"] as? Double
        else { return "\(name) 天气获取失败" }
        let code = (current["weather_code"] as? Int) ?? -1
        return "\(name) \(Int(temp.rounded()))°C \(describe(code))"
    }

    private static func describe(_ code: Int) -> String {
        switch code {
        case 0: return "晴"
        case 1, 2: return "多云"
        case 3: return "阴"
        case 45, 48: return "雾"
        case 51, 53, 55, 56, 57: return "毛毛雨"
        case 61, 63, 65, 66, 67, 80, 81, 82: return "雨"
        case 71, 73, 75, 77, 85, 86: return "雪"
        case 95, 96, 99: return "雷阵雨"
        default: return ""
        }
    }
}

struct IslandExtrasView: View {
    @ObservedObject var weather = IslandWeatherModel.shared
    @State private var now = Date()
    private let timer = Timer.publish(every: 30, on: .main, in: .common).autoconnect()

    private var greeting: String {
        let hour = Calendar.current.component(.hour, from: now)
        switch hour {
        case 5..<9: return "早上好宝宝，今天也要顺顺利利"
        case 9..<12: return "上午好宝宝，记得喝水"
        case 12..<14: return "中午好宝宝，吃点好的休息一下"
        case 14..<18: return "下午好宝宝，别太累"
        case 18..<23: return "晚上好宝宝，今天辛苦啦"
        default: return "夜深了宝宝，早点休息"
        }
    }

    private var systemText: String {
        let uptime = Int(ProcessInfo.processInfo.systemUptime)
        let days = uptime / 86400
        let hours = (uptime % 86400) / 3600
        let ramGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
        var diskText = ""
        if let values = try? URL(fileURLWithPath: NSHomeDirectory())
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let free = values.volumeAvailableCapacityForImportantUsage {
            diskText = " · 磁盘剩 \(free / 1_073_741_824)GB"
        }
        return "运行 \(days)天\(hours)时 · 内存 \(Int(ramGB.rounded()))GB\(diskText)"
    }

    var body: some View {
        HStack(spacing: 10) {
            Button {
                if let url = URL(string: "https://muse.ai") {
                    NSWorkspace.shared.open(url)
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .foregroundStyle(.pink)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("小仪").font(.caption.bold()).foregroundStyle(.white)
                        Text(greeting).font(.caption2).foregroundStyle(.gray).lineLimit(1)
                    }
                }
            }
            .buttonStyle(.plain)

            Divider().frame(height: 28)

            VStack(alignment: .leading, spacing: 1) {
                Text(weather.text).font(.caption).foregroundStyle(.white).lineLimit(1)
                Text(systemText).font(.caption2).foregroundStyle(.gray).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onAppear { weather.refreshIfNeeded() }
        .onReceive(timer) { date in
            now = date
            weather.refreshIfNeeded()
        }
    }
}
