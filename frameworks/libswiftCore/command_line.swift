@_silgen_name("_NSGetArgc")
private func _NSGetArgc() -> UnsafePointer<Int32>

@_silgen_name("_NSGetArgv")
private func _NSGetArgv() -> UnsafePointer<UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>>

// Swift caches both the raw argument vector and its strings, possibly before the host starts the guest.
private var processArguments = UnsafeBufferPointer(start: CommandLine.unsafeArgv, count: Int(CommandLine.argc)).map {
    String(cString: $0!)
}

extension CommandLine {
    public static var argc: Int32 {
        @_silgen_name("$ss11CommandLineO4argcs5Int32VvgZ")
        get { _NSGetArgc().pointee }
    }

    public static var unsafeArgv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?> {
        @_silgen_name("$ss11CommandLineO10unsafeArgvSpySpys4Int8VGSgGvgZ")
        get { _NSGetArgv().pointee }
    }

    public static var arguments: [String] {
        @_silgen_name("$ss11CommandLineO9argumentsSaySSGvgZ")
        get { processArguments }
        @_silgen_name("$ss11CommandLineO9argumentsSaySSGvsZ")
        set { processArguments = newValue }
        @_silgen_name("$ss11CommandLineO9argumentsSaySSGvMZ")
        _modify { yield &processArguments }
    }
}
