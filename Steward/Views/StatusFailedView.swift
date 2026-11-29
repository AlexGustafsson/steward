import SwiftData
import SwiftUI

struct StatusFailedView: View {
  var text: String
  @Binding var logs: [LogEntry]

  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack {
      Image(systemName: "xmark.circle.fill").symbolRenderingMode(.hierarchical).font(.largeTitle)
        .foregroundStyle(.red.gradient).symbolEffect(.wiggle, options: .nonRepeating)
      Spacer()
      Text(text).foregroundStyle(.red)
      if !logs.isEmpty {
        LogsView(entries: $logs)
      }
    }.padding()
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Dismiss") { dismiss() }.keyboardShortcut(.defaultAction)
        }
      }.padding(EdgeInsets(top: 20, leading: 40, bottom: 20, trailing: 40))
  }
}

#Preview {
  let logs: [LogEntry] = [
    LogEntry(
      time: .now, level: "DEBUG",
      msg:
        "Performing some very detailed and extraordinarily long task that will contain multiple lines",
      additionalProperties: ["key": .string("Value")]),
    LogEntry(
      time: .now, level: "INFO", msg: "Performing action",
      additionalProperties: ["key": .string("Value")]),
    LogEntry(
      time: .now, level: "WARN", msg: "Performing action",
      additionalProperties: ["key": .string("Value")]),
    LogEntry(
      time: .now, level: "ERROR", msg: "Performing action", error: "Failed to perform action",
      additionalProperties: ["key": .string("Value"), "error": .string("Failed to perform action")]),
  ]

  StatusFailedView(text: "Failure", logs: .constant(logs))
}
