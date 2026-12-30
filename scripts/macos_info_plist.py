"""Shared macOS Info.plist declarations for ZeroWork system integration."""

MARKDOWN_EXTENSIONS = ['md', 'markdown', 'mdown', 'mkd', 'mkdn']


def apply_system_integration(info: dict, port_name: str = 'ZeroWork', include_url_schemes: bool = True) -> dict:
    """Populate document types, UTI declarations, NSServices, and URL scheme."""
    info['CFBundleDocumentTypes'] = [
        {
            'CFBundleTypeName': 'Folder',
            'CFBundleTypeRole': 'Viewer',
            'LSHandlerRank': 'Alternate',
            'LSItemContentTypes': ['public.folder'],
        },
        {
            'CFBundleTypeName': 'Markdown Document',
            'CFBundleTypeRole': 'Editor',
            'LSHandlerRank': 'Alternate',
            'LSItemContentTypes': ['net.daringfireball.markdown'],
            'CFBundleTypeExtensions': list(MARKDOWN_EXTENSIONS),
        },
    ]
    info['UTImportedTypeDeclarations'] = [
        {
            'UTTypeIdentifier': 'net.daringfireball.markdown',
            'UTTypeDescription': 'Markdown Document',
            'UTTypeConformsTo': ['public.plain-text'],
            'UTTypeTagSpecification': {
                'public.filename-extension': list(MARKDOWN_EXTENSIONS),
                'public.mime-type': ['text/markdown'],
            },
        },
    ]
    info['NSServices'] = [
        {
            'NSMenuItem': {'default': '在 ZeroWork 中打开终端'},
            'NSMessage': 'openTerminalAtFolder',
            'NSPortName': port_name,
            'NSRequiredContext': {'NSTextContent': 'FilePath'},
            'NSSendFileTypes': ['public.directory', 'com.apple.resolvable', 'public.item'],
            'NSSendTypes': ['public.plain-text'],
        },
        {
            'NSMenuItem': {'default': '记入 ZeroWork 临时笔记'},
            'NSMessage': 'clipToScratchpad',
            'NSPortName': port_name,
            'NSRequiredContext': {},
            'NSSendTypes': ['public.utf8-plain-text', 'public.plain-text'],
        },
    ]
    if include_url_schemes:
        info['CFBundleURLTypes'] = [
            {
                'CFBundleURLName': 'com.zerowork.app.url',
                'CFBundleURLSchemes': ['zerowork'],
            },
        ]
    else:
        info.pop('CFBundleURLTypes', None)
    return info
