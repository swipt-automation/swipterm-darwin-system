// Entries of the Darwin System ABI whose upstream declarations no longer throw.
extension FileDescriptor {
  @_silgen_name("$s6System14FileDescriptorV5_read4into16retryOnInterrupts6ResultOySiAA5ErrnoVGSw_SbtKF")
  @usableFromInline
  internal func _readThrowing(
    into buffer: UnsafeMutableRawBufferPointer, retryOnInterrupt: Bool
  ) throws -> Result<Int, Errno> {
    _read(into: buffer, retryOnInterrupt: retryOnInterrupt)
  }

  @_silgen_name("$s6System14FileDescriptorV10_duplicate2as16retryOnInterrupts6ResultOyAcA5ErrnoVGACSg_SbtKF")
  @usableFromInline
  internal func _duplicateThrowing(
    as target: FileDescriptor?, retryOnInterrupt: Bool
  ) throws -> Result<FileDescriptor, Errno> {
    _duplicate(as: target, retryOnInterrupt: retryOnInterrupt)
  }
}
