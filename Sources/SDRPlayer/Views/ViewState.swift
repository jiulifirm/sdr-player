import SwiftUI

/// Drop-in replacement for `@State`.
///
/// Recent macOS SDKs declare `@State` as a macro whose plugin ships only with Xcode, so it fails to
/// build with the Command Line Tools alone. Wrapping `State<Value>` as a stored dynamic property gives
/// the same storage semantics and works with either toolchain.
@propertyWrapper
struct ViewState<Value>: DynamicProperty {
    private let storage: State<Value>

    init(wrappedValue: Value) {
        storage = State(initialValue: wrappedValue)
    }

    var wrappedValue: Value {
        get { storage.wrappedValue }
        nonmutating set { storage.wrappedValue = newValue }
    }

    var projectedValue: Binding<Value> { storage.projectedValue }
}
