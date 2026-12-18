import Foundation

// 歌词文本质量检查器词表与 Hepburn 长音映射（包内复用，避免与公开罗马音歌名转换词表耦合）。

extension LyricsTextQualityInspector {

    // MARK: - 包内测试暴露

    /// 供包内测试校验日语特征词表与英文排除词表严格互斥。
    static var distinctiveJapaneseWordSet: Set<String> { distinctiveJapaneseWords }

    /// 歌词检测使用的完整英文排除词表（共享基础词表 ∪ 歌词检测扩展词表），供包内测试校验互斥。
    static var allEnglishExclusionWordSet: Set<String> {
        JapaneseRomajiTransliterator.commonEnglishWordSet.union(lyricsCommonEnglishWords)
    }

    // MARK: - Hepburn 长音与词表常量

    /// Hepburn 长音拉丁元音（macron `āīūēō` 与 circumflex `âîûêô` 大小写）。
    static let hepburnLongVowelScalars: Set<UnicodeScalar> = Set(
        "ĀāĪīŪūĒēŌōÂâÎîÛûÊêÔô".unicodeScalars
    )

    static let hepburnLongVowelReplacements: [Character: String] = [
        "ā": "aa", "â": "aa",
        "ī": "ii", "î": "ii",
        "ū": "uu", "û": "uu",
        "ē": "ee", "ê": "ee",
        "ō": "ou", "ô": "ou"
    ]

    /// 歌词检测专属扩展英文词表（与 `JapaneseRomajiTransliterator` 公开歌名转换词表隔离，
    /// 避免 `"are"` / `"sore"` / `"ore"` / `"tame"` 等纯日语罗马音歌名失去假名回退）。
    static let lyricsCommonEnglishWords: Set<String> = [
        "a", "i", "you", "are", "she", "see", "too", "ten", "yo", "tea", "sea", "bee", "die", "tie",
        "pie", "toe", "due", "use", "eye", "ore", "some", "into", "onto", "none", "open", "fire",
        "sore", "tame", "shoe", "even", "wise", "rise", "size", "join", "ruin", "pair", "fair",
        "hair", "before", "shine", "share", "shore", "shame", "shade", "inside", "beside", "house",
        "mouse", "noise", "pause", "choose", "chose", "chase", "erase", "season", "reason",
        "horizon", "sunrise", "arise", "desire", "retire", "entire", "machine", "marine", "routine",
        "chain", "shone", "chair", "repair", "token", "chosen", "dozen", "reuse", "refuse", "amuse",
        "abuse", "adore", "aside", "reside", "abide", "guide", "shake", "parade", "evade", "invade",
        "oppose", "suppose", "impose", "propose", "someone", "anyone", "awake", "remain", "idea",
        "wine", "define", "paradise"
    ]

    /// 高辨识度日语虚词、助词与歌词高频词表（与 `allEnglishExclusionWordSet` 严格互斥）。
    static let distinctiveJapaneseWords: Set<String> = [
        "wa", "wo", "ga", "ni", "mo", "kara", "dake", "sae", "kedo", "keredo", "nara",
        "yori", "shika", "kamo", "koto", "kono", "sono", "ano", "dono", "kore",
        "konna", "sonna", "anna", "donna", "watashi", "boku", "kimi", "anata",
        "atashi", "bokura", "watashitachi", "ima", "mada", "mou", "zutto", "kitto", "motto",
        "yappari", "yahari", "hontou", "honto", "itsumo", "itsuka", "nanimo", "daremo", "doko",
        "naze", "doushite", "nante", "nanka", "mitai", "desu", "deshou", "desho", "masu",
        "mashita", "masen", "nai", "janai", "datte", "dakara", "soshite", "tada", "ne",
        "nda", "noda", "kuru", "iku", "iru", "aru", "suru", "shite", "shita", "shiteru",
        "naraba", "nagara", "kokoro", "sekai", "ashita", "kinou", "kyou", "yoru", "asa", "sora",
        "kaze", "yume", "namida", "egao", "kotoba", "omoi", "hitotsu", "futari", "hitori",
        "minna", "subete", "zenbu", "ichiban", "sukoshi", "takusan", "daijoubu", "arigatou",
        "sayonara", "gomen", "onegai", "wakaranai", "shiranai", "dekinai", "mienai", "kikoenai"
    ]

    /// 典型日语动词/形容词罗马音活用尾缀（配合词长 >= 5 使用）。
    static let distinctiveJapaneseSuffixes: [String] = [
        "nai", "masu", "desu", "mashita", "deshou", "nakute", "kedo", "nagara", "teru", "teiru",
        "shite", "shita", "chau", "chatta", "rareru", "katta", "datta", "natta", "matta",
        "kutta", "tatta"
    ]
}
