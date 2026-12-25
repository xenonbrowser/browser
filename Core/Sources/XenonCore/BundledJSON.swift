import Foundation

extension Bundle {
    /// Decodes the JSON file `resource`, or answers `fallback` when it is missing or does not decode.
    /// It reads the file where it is called, so call it off the main actor.
    public func decodeJSON<Value: Decodable>(_ type: Value.Type, resource: String, subdirectory: String? = nil,
                                             fallback: @autoclosure () -> Value) -> Value {
        guard let file = url(forResource: resource, withExtension: "json", subdirectory: subdirectory),
              let data = try? Data(contentsOf: file),
              let value = try? JSONDecoder().decode(type, from: data) else { return fallback() }
        return value
    }
}
