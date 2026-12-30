#!/usr/bin/env python3
"""Verify shared macOS Info.plist system integration declarations."""
import plistlib
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from macos_info_plist import MARKDOWN_EXTENSIONS, apply_system_integration


class MacOSInfoPlistTest(unittest.TestCase):
    def test_document_types_uti_services_and_url_scheme(self):
        info = {'CFBundleIdentifier': 'com.zerowork.app'}
        result = apply_system_integration(info, 'ZeroWork')
        self.assertIs(result, info)

        # Round-trip through plistlib to ensure pure plist-serializable types.
        parsed = plistlib.loads(plistlib.dumps(info))

        doc_types = {d['CFBundleTypeName']: d for d in parsed['CFBundleDocumentTypes']}
        self.assertIn('Folder', doc_types)
        self.assertEqual(doc_types['Folder']['LSHandlerRank'], 'Alternate')
        self.assertEqual(doc_types['Folder']['LSItemContentTypes'], ['public.folder'])
        self.assertEqual(doc_types['Folder']['CFBundleTypeRole'], 'Viewer')

        self.assertIn('Markdown Document', doc_types)
        self.assertEqual(doc_types['Markdown Document']['LSHandlerRank'], 'Alternate')
        self.assertEqual(doc_types['Markdown Document']['CFBundleTypeRole'], 'Editor')
        self.assertEqual(doc_types['Markdown Document']['LSItemContentTypes'], ['net.daringfireball.markdown'])
        self.assertEqual(doc_types['Markdown Document']['CFBundleTypeExtensions'], MARKDOWN_EXTENSIONS)

        utis = {u['UTTypeIdentifier']: u for u in parsed['UTImportedTypeDeclarations']}
        self.assertIn('net.daringfireball.markdown', utis)
        md_uti = utis['net.daringfireball.markdown']
        self.assertEqual(md_uti['UTTypeConformsTo'], ['public.plain-text'])
        self.assertEqual(md_uti['UTTypeTagSpecification']['public.filename-extension'], MARKDOWN_EXTENSIONS)
        self.assertEqual(md_uti['UTTypeTagSpecification']['public.mime-type'], ['text/markdown'])

        services = {s['NSMessage']: s for s in parsed['NSServices']}
        self.assertIn('openTerminalAtFolder', services)
        self.assertEqual(services['openTerminalAtFolder']['NSPortName'], 'ZeroWork')
        self.assertEqual(services['openTerminalAtFolder']['NSMenuItem']['default'], '在 ZeroWork 中打开终端')
        self.assertEqual(services['openTerminalAtFolder']['NSSendFileTypes'], ['public.directory', 'com.apple.resolvable', 'public.item'])
        self.assertEqual(services['openTerminalAtFolder']['NSRequiredContext'], {'NSTextContent': 'FilePath'})

        self.assertIn('clipToScratchpad', services)
        self.assertEqual(services['clipToScratchpad']['NSPortName'], 'ZeroWork')
        self.assertEqual(services['clipToScratchpad']['NSMenuItem']['default'], '记入 ZeroWork 临时笔记')
        self.assertEqual(services['clipToScratchpad']['NSRequiredContext'], {})
        self.assertIn('public.utf8-plain-text', services['clipToScratchpad']['NSSendTypes'])

        url_types = parsed['CFBundleURLTypes']
        self.assertEqual(len(url_types), 1)
        self.assertEqual(url_types[0]['CFBundleURLName'], 'com.zerowork.app.url')
        self.assertEqual(url_types[0]['CFBundleURLSchemes'], ['zerowork'])

    def test_disable_url_schemes_for_ui_check_bundles(self):
        info = {'CFBundleIdentifier': 'com.zerowork.uicheck'}
        apply_system_integration(info, 'ZeroWork-UI-Check', include_url_schemes=False)
        self.assertNotIn('CFBundleURLTypes', info)
        self.assertEqual(info['NSServices'][0]['NSPortName'], 'ZeroWork-UI-Check')


if __name__ == '__main__':
    unittest.main()
