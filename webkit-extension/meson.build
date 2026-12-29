extension_files = files(
    'Main.vala',
    'MailPage.vala',
)

webkit_extension = shared_module('org.orbylis.mail-webkit-extension',
    extension_files,
    dependencies: extension_dependencies,
    install: true,
    install_dir: webkit2_extension_path
)

