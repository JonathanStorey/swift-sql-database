import Observation

extension Database.Context {
    /// Tells all who read through this context that anything may have changed.
    func notify() { registrar.withMutation(of: self, keyPath: \.saved) {} }

    /// Tells those who read the value with `id` that it changed. Never call it while holding the drafts, as one may read them at once.
    func notify(id: Database.Row.ID) { registrar(for: id).withMutation(of: self, keyPath: \.saved) {} }

    /// Has whoever reads now told by the next ``notify(id:)`` of `id`, even when no value has it yet.
    func register(id: Database.Row.ID) { registrar(for: id).access(self, keyPath: \.saved) }

    /// The registrar for the observers of the value with `id`. Some other ids share it, whose observers then read again for nothing.
    /// One for each id would have to be let go of, and a key path for each makes a fetch in a view three times as slow.
    private func registrar(for id: Database.Row.ID) -> ObservationRegistrar { registrars[id.hashValue & 255] }
}
