@{
    Severity     = @('Error', 'Warning')
    ExcludeRules = @(
        # These are console scripts: coloured progress messages are intentional.
        'PSAvoidUsingWriteHost',
        # Lab automation receives passwords from Azure Run Command as plain parameters and converts them at once.
        'PSAvoidUsingConvertToSecureStringWithPlainText'
    )
}
