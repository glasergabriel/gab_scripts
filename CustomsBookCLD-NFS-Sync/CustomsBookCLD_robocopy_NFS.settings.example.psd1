# Copy to CustomsBookCLD_robocopy_NFS.settings.psd1 and fill in your values.
# That file stays on the computer: it is not in git and updates do not replace it.
@{
    SourcePath    = 'F:\dumps\SQL01\CustomsBookCLD\FULL_COPY_ONLY'
    NfsServerIP   = @('192.0.2.10', '192.0.2.11')
    NfsExportPath = '/mnt/Data/CustomsBookCLD'
}
