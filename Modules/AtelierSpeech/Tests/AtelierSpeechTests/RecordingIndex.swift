import Foundation
@testable import AtelierSpeech

// Generated from the recording/word entries of the source-only provenance manifests.
// Keep exact prompts, byte counts, and SHA-256 values aligned with Resources/Recordings.
enum RecordingIndex {
    static var sourceDirectory: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/AtelierSpeech/Resources/Recordings", isDirectory: true)
    }

    static func matching(_ text: String) -> Recording? {
        entries.first { Recording.key($0.prompt) == Recording.key(text) }
    }

    static let entries: [Recording] = [
        Recording(prompt: "bonjour", file: "dbb84a9645cb72b9.mp3", bytes: 8985, sha256: "dbb84a9645cb72b985399e4a3bcd41c326bccd9782ade8704e6342405d4d0860"),
        Recording(prompt: "le prénom", file: "f636648ea22b1030.mp3", bytes: 13164, sha256: "f636648ea22b1030e37a63c90fb9f9573672d86f4bda2b439bb9e075fd8d2197"),
        Recording(prompt: "habiter", file: "20c48e0e6e1a8f81.mp3", bytes: 8149, sha256: "20c48e0e6e1a8f8147ef965c5ffe8a5298f417ffccd1904290afc1d0163b3cc4"),
        Recording(prompt: "parler", file: "8e07fdee9854378a.mp3", bytes: 8776, sha256: "8e07fdee9854378a30ed602a968d61db0d00810446f0b8b816b74f9ed92c2589"),
        Recording(prompt: "enchanté", file: "45fafdec2007d9b7.mp3", bytes: 13373, sha256: "45fafdec2007d9b70d71c8a7f2cc45b05b0e48e97bad8470522bdf5c98a78854"),
        Recording(prompt: "la langue", file: "24ce178d8076e208.mp3", bytes: 9194, sha256: "24ce178d8076e208c3c5b59d9ff03ee226242cbab9d3cdf9bf66a6e76465b2fb"),
        Recording(prompt: "le fromage", file: "09ccc86a2c4ce3d2.mp3", bytes: 10448, sha256: "09ccc86a2c4ce3d2a65718da52b7f3b00fa9f65df6a76453388cf361bf466489"),
        Recording(prompt: "le pain", file: "aa82a88b1605540b.mp3", bytes: 8358, sha256: "aa82a88b1605540bb5c3581d2046cf7b904fd5f1c3e66f0972abdcdf3de064ce"),
        Recording(prompt: "acheter", file: "f5f0e33c21fb9cfd.mp3", bytes: 12119, sha256: "f5f0e33c21fb9cfd64268e708fa3b3cfcc50ede8db814999d61e4e602b7c4712"),
        Recording(prompt: "combien", file: "b3c43f0d3da2b663.mp3", bytes: 8358, sha256: "b3c43f0d3da2b6634964129fbfafe7641135bc82fc216abe4a2ee765df9f0920"),
        Recording(prompt: "frais", file: "c6cf882344e2c689.mp3", bytes: 7940, sha256: "c6cf882344e2c689d63da10ae100ff1556fd3ac121da768cbadfd77320655fed"),
        Recording(prompt: "le café", file: "970ac471700368ef.mp3", bytes: 8985, sha256: "970ac471700368efbfe62935383346173afdde95ab2e49d0ef1e6b384f3921b8"),
        Recording(prompt: "le thé", file: "343fb45d2e8eb7a4.mp3", bytes: 8567, sha256: "343fb45d2e8eb7a40a0f8ebc0713c15b9dbd8ae473e94f49a1d54fd5c029ce90"),
        Recording(prompt: "l’eau", file: "44deef7b2cb967b2.mp3", bytes: 6686, sha256: "44deef7b2cb967b22056d08dd9f976843fc1dbe582739463bb2420a55b219daa"),
        Recording(prompt: "prendre", file: "86c087fb1787ce41.mp3", bytes: 9403, sha256: "86c087fb1787ce41bd847492d83f38d726b321a88e43406c59461941f6333dbf"),
        Recording(prompt: "vouloir", file: "f186f62ff4961162.mp3", bytes: 10239, sha256: "f186f62ff496116235db694bf94093de26f430b68dd749bc6d15d2d217f36769"),
        Recording(prompt: "chaud", file: "19cea074ed39bca9.mp3", bytes: 7940, sha256: "19cea074ed39bca943c82905e2026170a2a518413b64800fbad5629da3bbabe3"),
        Recording(prompt: "la cuisine", file: "c33a1ccd469638cb.mp3", bytes: 10448, sha256: "c33a1ccd469638cbc99d43a72ff16d320b9ed3b77d327c775d3f0a533cb790f4"),
        Recording(prompt: "la famille", file: "e351b07a75137bcb.mp3", bytes: 13791, sha256: "e351b07a75137bcb666d55c5c3a8d55fe192879b43188f5ab587421d7ad1c194"),
        Recording(prompt: "le frère", file: "cc95651f0afad077.mp3", bytes: 12746, sha256: "cc95651f0afad0775879c8e5e0949b9264fc2ff98a222c9bffc66fee5d7deb6c"),
        Recording(prompt: "grand", file: "900e9c840117f149.mp3", bytes: 8149, sha256: "900e9c840117f149ed043cf6268bb7d71fd2bb94ae0140a3c82c79b419c2336a"),
        Recording(prompt: "petit", file: "6331a229771e96ff.mp3", bytes: 8149, sha256: "6331a229771e96ffce9ea53b6f6e97b0e194acfebddad9bf29e38515be982a69"),
        Recording(prompt: "venir", file: "a411b7377f5f1f30.mp3", bytes: 8776, sha256: "a411b7377f5f1f301a93b124b6c1a9453e24d4f3f9821a14367eba7bf2c563d1"),
        Recording(prompt: "pouvoir", file: "fabe9445f86fa399.mp3", bytes: 9821, sha256: "fabe9445f86fa399de308b3f5241c678b37e94ecd5cc5fad66a1c6ba996a7fb1"),
        Recording(prompt: "disponible", file: "084f583d67528196.mp3", bytes: 10448, sha256: "084f583d67528196fbeae6d3b2a87852fd97d49d7b8d4db089f70cbfc06c611d"),
        Recording(prompt: "visiter", file: "b57db9bea3036bf0.mp3", bytes: 10030, sha256: "b57db9bea3036bf0684c00632c4c7ebbf335a1216b91d178a8b7f0d0c516b919"),
        Recording(prompt: "l’heure", file: "80f077656a18c4b5.mp3", bytes: 10239, sha256: "80f077656a18c4b53de81d780bcffcc08a640449a50ad9fd5c17aaba1136bb53"),
        Recording(prompt: "la montagne", file: "b875f8c8ee272786.mp3", bytes: 10448, sha256: "b875f8c8ee272786719beb407d6964c31f9fc7292b5e8cc29f6f698a3575bc2a"),
        Recording(prompt: "partir", file: "c135642bc81f9acb.mp3", bytes: 9403, sha256: "c135642bc81f9acb4528966adb187f0ed8181b81b09ce110e0392987e887598d"),
        Recording(prompt: "dormir", file: "40aa1ad3e3f346d6.mp3", bytes: 8985, sha256: "40aa1ad3e3f346d640a4c8e3a4a4822a972dd34027fa503c7de26993087364ea"),
        Recording(prompt: "fatigué", file: "c2344b78f762c260.mp3", bytes: 9821, sha256: "c2344b78f762c26037f2133b118d1b06a9c848b253c70c73bf3fd01f47a5c3cb"),
        Recording(prompt: "la vue", file: "7e75140a9a59831c.mp3", bytes: 7731, sha256: "7e75140a9a59831c7e8a3c746cdee7a05e16b25d03a8ea7b3fecc12b92b1bc77"),
        Recording(prompt: "le loyer", file: "bf3623fac552a9e7.mp3", bytes: 9821, sha256: "bf3623fac552a9e7b091db5db7b635b374f318d7115069ad3f52ad3ef15f3387"),
        Recording(prompt: "chercher", file: "95ea7451c8772ee7.mp3", bytes: 7522, sha256: "95ea7451c8772ee7ece8cb4ab484cf43cb289cfc9f68659d6ce6f8ac0ef586cf"),
        Recording(prompt: "louer", file: "6ee0ad28a5aaa055.mp3", bytes: 7522, sha256: "6ee0ad28a5aaa055153fc0263c125ab0ec503099d9eb368bbca0f8edd2ff73e6"),
        Recording(prompt: "calme", file: "da99ac5961a5da89.mp3", bytes: 8985, sha256: "da99ac5961a5da89d5ae8a542596ead3202f13d0a698b8774cc0e69e9edc3a96"),
        Recording(prompt: "lumineux", file: "5d82786e5fb15dc1.mp3", bytes: 8567, sha256: "5d82786e5fb15dc178963249bf4b61bb836bba2f9bf5bb9f47ce8581cf585359"),
        Recording(prompt: "remplir", file: "e2ef6e9c5eb6f54c.mp3", bytes: 8776, sha256: "e2ef6e9c5eb6f54c140a199232e524bac808f4cb38766f273cba44970c668c61"),
        Recording(prompt: "le retard", file: "976aeb35a2170d52.mp3", bytes: 14209, sha256: "976aeb35a2170d52a4ddcd23fd9d3c509b84560f0bb5633f2a082c35d501fe1f"),
        Recording(prompt: "pourtant", file: "87fb20eb12c82551.mp3", bytes: 10656, sha256: "87fb20eb12c82551f745b0756ab60beaeb9a807d6ed5e2a57cad5162dd250f2d"),
        Recording(prompt: "c’est pourquoi", file: "c6dfc3d2f096e514.mp3", bytes: 13373, sha256: "c6dfc3d2f096e514cadf784de5d94ad4ed73de6943331edd4f98b7f3f7ac3517"),
        Recording(prompt: "l’avantage", file: "15e1663644228057.mp3", bytes: 11283, sha256: "15e166364422805769cc5f8af5581a88cce15dfd4777258edf4fabc4a3043025"),
        Recording(prompt: "la correspondance", file: "9f621bda89d41791.mp3", bytes: 12328, sha256: "9f621bda89d41791ce59d7bf25138d69e91e3d0b452e4ea4286b62d8e17d250f"),
        Recording(prompt: "ponctuel", file: "1d9a673189cf4f8e.mp3", bytes: 9194, sha256: "1d9a673189cf4f8e81560852c435d46e0578046612009c8cce5239f561435359"),
        Recording(prompt: "économique", file: "bf97159c88948657.mp3", bytes: 14418, sha256: "bf97159c8894865747c7e8b0a5590b566ef2559f4757be1a029648c73d8ca85e"),
        Recording(prompt: "en revanche", file: "3d3b116474781b2a.mp3", bytes: 14418, sha256: "3d3b116474781b2a4b11ef688428f74b86324b40b3bea6b986be23a2fdc36f20"),
        Recording(prompt: "finalement", file: "5c3488a691286c80.mp3", bytes: 9194, sha256: "5c3488a691286c808471fe3c04c1bdd8b0b766a4f4a40f78cbf5dc24214fedb3"),
    ]
}
