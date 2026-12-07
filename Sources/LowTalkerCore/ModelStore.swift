import ModelStorage

// [LAW:one-way-deps] Dictation keeps a typed proof of the engine it can load.
// ModelStorage knows only the model's parts and manifest layout.
public typealias ModelStore = ModelStorage.ModelStore<Model>
public typealias InstalledModel = ModelStorage.InstalledModel<Model>
public typealias ModelStoreError = ModelStorage.ModelStoreError<Model>
public typealias Manifest = ModelStorage.Manifest
public typealias ManifestError = ModelStorage.ManifestError
