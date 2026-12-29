from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class SubtitleSearchTests(unittest.TestCase):
    def test_single_search_field(self):
        source = (ROOT / 'Vesper/Features/Player/SubtitleSearch.swift').read_text()
        view = source[source.index('struct SubtitleSearchView:'):]
        self.assertEqual(view.count('TextField('), 1)
        self.assertIn('Button("搜索", systemImage: "magnifyingglass")', view)
        self.assertNotIn('Picker(', view.split('private var failureList:', 1)[0])
        self.assertIn('SubtitleFilterMenu(rows: rows', view)
        self.assertIn('rows.filter(filter.matches)', view)
        self.assertIn('Button("停止搜索", systemImage: "stop.circle") { cancelWork() }', view)
        self.assertIn('if isSearching { cancelWork() }', view)
        self.assertIn('DisclosureGroup(isExpanded: $showFailures)', view)
        self.assertNotIn('.toolbar(.hidden, for: .navigationBar)', view)
        self.assertIn('.navigationTitle("搜索字幕")', view)
        self.assertIn('.presentationBackground(Color(uiColor: .systemGroupedBackground))', view)
        self.assertIn('@concurrent private nonisolated static func configuredProviders', view)
        self.assertNotIn('LabeledContent(', view)
        self.assertIn('query == originalKeyword ? ids : SubtitleLookup.filenameIDs(query)', view)
        self.assertIn('searchIDs.isEmpty || providers.isEmpty', view)

    def test_downloaded_subtitle_display(self):
        playback = ROOT / 'Vesper/Infrastructure/Playback'
        core = (playback / 'PlaybackCore.swift').read_text()
        driver = (playback / 'AetherDriver.swift').read_text()
        self.assertLess(core.index('self.snapshot.time += self.timelineOffset'),
                        core.index('driver.refreshSubtitles(at: self.snapshot.time)'))
        self.assertIn('downloadedSubtitles.values.contains(where: { $0.id == id })', driver)
        self.assertIn('downloaded ? mediaTime : engine.sourceTime', driver)
        self.assertIn('timeline.frame(at: time - delay)', driver)
        self.assertIn('subtitleCanvas?.removeFromSuperview()', driver)
        self.assertIn('cueSubscription = nil', driver)
        self.assertIn('engine.setNativeSubtitleRendering(native)', driver)
        self.assertIn('timeShift: shift - delay', driver)
        self.assertIn('engine.subtitleFrameOverlayProvider = nil', driver)

    def test_subtitle_style_localizations(self):
        import re
        settings = (ROOT / 'Vesper/Features/Settings/PlaybackSettingsView.swift').read_text()
        panel = settings.split('struct PlayerSubtitleSettingsView:', 1)[1].split('struct DanmakuSettingsView:', 1)[0]
        keys = set(re.findall(r'"([^"\n]*[\u4e00-\u9fff][^"\n]*)"', panel))
        self.assertTrue({'字幕延迟', '字幕预览', '描边宽度'} <= keys)
        for table in (ROOT / 'Vesper/Resources').glob('*.lproj/Localizable.strings'):
            contents = table.read_text()
            for key in keys:
                self.assertEqual(contents.count(f'"{key}" = '), 1, (table, key))

    @unittest.skipUnless(shutil.which('swiftc'), 'Swift compiler required')
    def test_subtitle_timeline(self):
        renderer = (ROOT / 'Vesper/Infrastructure/Playback/SubtitleRenderer.swift').read_text()
        timeline = renderer[renderer.index('struct SubtitleTimeline:'):renderer.index('struct SubtitleFrame:')]
        swift = '''
struct SubtitleCue: Sendable { let startTime, endTime: Double; let text: String }
struct SubtitleFrame {
    var text = ""
    mutating func append(_ cue: SubtitleCue) { text += cue.text }
}
''' + timeline + '''
let t = SubtitleTimeline([.init(startTime: 2, endTime: 3, text: "B"),
                          .init(startTime: 1, endTime: 5, text: "A"),
                          .init(startTime: 3, endTime: 4, text: "C")])
for (time, expected) in [(0.0,""), (2,"AB"), (3,"AC"), (4,"A"), (5,""), (1,"A"), (.nan,"")] {
    precondition(t.frame(at: time).text == expected)
}
precondition(SubtitleTimeline().frame(at: 0).text.isEmpty)
'''
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / 'timeline.swift'
            path.write_text(swift)
            binary = path.with_suffix('')
            subprocess.run(['swiftc', str(path), '-o', str(binary)], check=True)
            subprocess.run([str(binary)], check=True)

    def test_provider_settings_and_search(self):
        settings = (ROOT / 'Vesper/Features/Settings/PlaybackSettingsView.swift').read_text()
        search = (ROOT / 'Vesper/Features/Player/SubtitleSearch.swift').read_text()
        page = settings.split('struct SubtitleSettingsView:', 1)[1].split('struct PlayerSubtitleSettingsView:', 1)[0]
        self.assertEqual(page.count('ForEach(providers'), 1)
        self.assertIn('EditButton()', page)
        self.assertEqual(page.count('.keyboardDismissToolbar()'), 1)
        self.assertIn('.focused(focusedProvider, equals: provider)', page)
        self.assertIn('if on && saved.isEmpty { expanded = provider }', page)
        self.assertIn('if isExpanded {', page)
        self.assertIn('.buttonStyle(SubtitleDisclosureStyle(expanded: isExpanded))', page)
        self.assertIn('.textFieldStyle(.plain)', page)
        self.assertNotIn('.textFieldStyle(.roundedBorder)', page)
        self.assertIn('guard !loaded else { return }', page)
        self.assertIn('if key != saved { return "更改未保存" }', page)
        self.assertIn('.onMove', settings)
        self.assertIn('SubtitleProvider.ordered(providerOrder).filter', search)
        self.assertIn('for provider in providers {', search)
        self.assertIn('await SubtitleService.search(provider, query: lookup)', search)
        for obsolete in ('withTaskGroup', 'nextPage', '加载更多', '"page"'):
            self.assertNotIn(obsolete, search)
        self.assertIn('SecureField("API Key"', settings)
        self.assertNotIn('SecureField(', search)
        self.assertIn('provider.preference', settings)
        self.assertIn('object(forKey: provider.preference)', search)
        self.assertIn('kSecAttrAccount as String: provider.rawValue', search)
        self.assertIn('enabled && !SubtitleKey(provider: provider).read().isEmpty', search)
        for host in ('api.subsource.net', 'api.subdl.com', 'sub.wyzie.io', 'api.opensubtitles.com'):
            self.assertIn('https://' + host + '/', search)

    def test_localizations_and_target(self):
        project = (ROOT / 'Vesper.xcodeproj/project.pbxproj').read_text()
        self.assertIn('Vesper/Features/Player/SubtitleSearch.swift', project)
        for strings in (ROOT / 'Vesper/Resources').glob('*.lproj/Localizable.strings'):
            text = strings.read_text()
            for key in ('停止搜索', '清除搜索', '清除筛选', '筛选', '全部', '字幕源搜索失败', '字幕格式', '字幕来源', '没有符合筛选条件的字幕',
                        '选择字幕语言', '字幕源搜索顺序', '搜索字幕', '片名或番号', '全部语言', '返回搜索结果', '请检查 API Key', '获取 API Key',
                        '收起键盘', '未设置 API Key', '已保存 API Key', '更改未保存', '展开', '收起', '按顺序搜索已启用且已保存 API Key 的字幕源。点按网站名称设置密钥，点按「编辑」调整顺序。',
                        '在线字幕源', '管理在线字幕源。字幕样式与同步可在播放界面调整。', '请在字幕设置中启用字幕源并保存 API Key。',
                        '已达到请求或下载上限', '无法获取字幕，请重试。', '未找到可用字幕'):
                self.assertEqual(text.count(f'"{key}" ='), 1, strings)

    @unittest.skipUnless(shutil.which('swiftc'), 'Swift compiler required')
    def test_identifiers_and_provider_parsing(self):
        source = (ROOT / 'Vesper/Features/Player/SubtitleSearch.swift').read_text()
        model = source[source.index('enum SubtitleProvider:'):source.index('private enum SubtitleFailure')]
        checks = r'''
typealias Lookup = SubtitleLookup
precondition(Lookup.filenameIDs("Movie [imdb-tt0123456].mkv") == ["imdb_id": "123456"])
precondition(Lookup.filenameIDs("Movie {tmdb-42}.mp4") == ["tmdb_id": "42"])
precondition(Lookup.filenameIDs("Movie.2025.1080p.mkv").isEmpty)
precondition(Lookup.filenameIDs("Show.S01E02.[tmdb-42].mkv") == ["parent_tmdb_id":"42", "season_number":"1", "episode_number":"2"])
precondition(Lookup.searchTitle("S1E1", metadata: "Show", localFile: nil) == "Show")
precondition(Lookup.searchTitle("第一季", metadata: "剧名", localFile: nil) == "剧名")
precondition(Lookup.searchTitle("第一季", metadata: nil, localFile: nil).isEmpty)
precondition(Lookup.searchTitle("Show.S01E02.1080p.mkv", metadata: nil, localFile: nil) == "Show")
precondition(Lookup.searchTitle("S1E1", metadata: nil, localFile: URL(fileURLWithPath: "/Series/Show/Season 1/S1E1.mkv")) == "Show")
precondition(Lookup.identifiers(imdb: nil, tmdb: "51", season: 0, episode: 2) ==
    ["parent_tmdb_id": "51", "season_number": "0", "episode_number": "2"])
precondition(Lookup.keyword("[abc-123].1080p.mp4") == "ABC-123")
let base = URL(string: "https://www.subtitlecat.com/index.php")!
let rows = try Lookup.catLinks(#"<a href="subs/42/Some%20Movie.html">x</a><a href="https://other.test/subs/1/x.html">x</a>"#, page: base)
precondition(rows.count == 1 && rows.first?.title == "Some Movie")
let anchor = #"<a id="download_zh-CN" onclick="log_download(1);" href="/subs/42/Movie-zh-CN.srt">Download</a>"#
let files = try Lookup.catLinks(anchor + anchor, page: base, title: "Movie")
precondition(files.count == 1 && files[0].language == "zh-CN")
precondition(rows[0].website == "Subtitle Cat" && rows[0].format == nil)
precondition(files[0].website == "Subtitle Cat" && files[0].format == "SRT")
let pack = OnlineSubtitle(title: "Series", language: "ja", source: .subsource(4))
let file = OnlineSubtitle(title: "Episode.srt", language: pack.language, source: .entry(pack.id, 2, pack.provider))
precondition(pack.format == "ZIP" && file.format == "SRT" && file.website == "SubSource")
precondition(file.id == "ss:4#2")
precondition(OnlineSubtitle.languageID(" English ") == "en")
precondition(OnlineSubtitle.languageID("chinese-simplified") == files[0].languageID)
precondition(OnlineSubtitle.languageID("zh_TW") != files[0].languageID)
let filters = SubtitleFilters(language: "ja", website: "SubSource", format: "SRT")
precondition([pack, file, files[0]].filter(filters.matches).map(\.id) == [file.id])
precondition(!SubtitleFilters().active && SubtitleFilters().matches(rows[0]))
precondition(OnlineSubtitle(title: "Episode.ass", language: "en", source: .entry(pack.id, 3, pack.provider)).format == "ASS")
precondition(!Lookup.allowed(URL(string: "https://opensubtitles.com.evil.test/x")!, cat: false))
let json = #"{"data":[{"attributes":{"language":"en","files":[{"file_id":7,"file_name":"sample"}]}}],"total_pages":1}"#
let page = try JSONDecoder().decode(Lookup.Page.self, from: Data(json.utf8))
precondition(page.results.first?.id == "os:7")
let query = SubtitleQuery(ids: Lookup.identifiers(imdb: "tt0123456", tmdb: nil, season: 2, episode: 3), title: "Series", language: "en")
precondition(SubtitleProvider.ordered("") == SubtitleProvider.allCases)
let order = SubtitleProvider.ordered("Wyzie Subs|unknown|OpenSubtitles|Wyzie Subs")
precondition(order == [.wyzie, .open, .subsource, .subdl])
precondition(SubtitleProvider.ordered(order.map(\.rawValue).joined(separator: "|")) == order)
precondition(query.parameters(for: .open)["parent_imdb_id"] == "123456")
precondition(query.parameters(for: .wyzie)["id"] == "tt0123456")
precondition(query.parameters(for: .wyzie)["episode"] == "3")
precondition(query.parameters(for: .subsource)["imdb"] == "tt0123456")
precondition(query.parameters(for: .subdl)["type"] == "tv")
let movie = SubtitleQuery(ids: ["tmdb_id":"42"], title: "Movie", language: "")
precondition(movie.parameters(for: .subsource)["q"] == "Movie")
precondition(movie.parameters(for: .wyzie)["id"] == "42")
precondition(movie.parameters(for: .subdl)["tmdb_id"] == "42")
'''
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'main.swift'
            path.write_text('import Foundation\n' + model + checks)
            binary = Path(directory) / 'test'
            subprocess.run(['swiftc', str(path), '-o', str(binary)], check=True)
            subprocess.run([str(binary)], check=True)
