// Overload exported by the macOS ArgumentParserInternal build but absent from upstream swift-argument-parser.
extension CommandConfiguration {
  public init(
    commandName: String? = nil,
    _superCommandName: String,
    abstract: String = "",
    usage: String? = nil,
    discussion: String = "",
    version: String = "",
    shouldDisplay: Bool = true,
    subcommands: [ParsableCommand.Type] = [],
    defaultSubcommand: ParsableCommand.Type? = nil,
    helpNames: NameSpecification? = nil
  ) {
    self.init(
      commandName: commandName, _superCommandName: _superCommandName, abstract: abstract, usage: usage,
      discussion: discussion, version: version, shouldDisplay: shouldDisplay, subcommands: subcommands,
      groupedSubcommands: [], defaultSubcommand: defaultSubcommand, helpNames: helpNames, aliases: [])
  }
}
