import Foundation
import Testing
@testable import Flayer

/// Device descriptions are invented; none is a real person's device.
@Suite("Audio device classification")
struct AudioDeviceClassifierTests {
    struct Row: Sendable, CustomTestStringConvertible {
        var label: String
        var facts: AudioDeviceReading
        var expected: AudioDeviceClass
        var family: AirPodsFamily? = nil
        var basis: AudioDeviceClassification.Basis? = nil
        var testDescription: String { label }
    }

    static let rows: [Row] = [
        Row(label: "built-in speakers by data source", facts: .fake("a", "MacBook Pro Speakers", .builtIn, source: .internalSpeaker), expected: .builtInSpeakers, basis: .dataSource),
        Row(label: "built-in speakers, no data source (desktop Mac)", facts: .fake("a", "Mac mini Speakers", .builtIn), expected: .builtInSpeakers, basis: .transport),
        Row(label: "built-in data source of an unknown kind", facts: .fake("a", "Built-in Output", .builtIn, source: .other), expected: .builtInSpeakers, basis: .transport),
        Row(label: "built-in jack with headphones plugged in", facts: .fake("a", "MacBook Pro Speakers", .builtIn, source: .headphones), expected: .wiredHeadphones, basis: .dataSource),
        Row(label: "built-in jack, name says headphones, no data source", facts: .fake("a", "External Headphones", .builtIn), expected: .wiredHeadphones, basis: .name),
        Row(label: "built-in line out", facts: .fake("a", "Line Out", .builtIn, source: .lineOut), expected: .externalSpeakers, basis: .dataSource),
        Row(label: "built-in optical", facts: .fake("a", "Digital Out", .builtIn, source: .digital), expected: .externalSpeakers, basis: .dataSource),
        Row(label: "USB DAC", facts: .fake("b", "USB Audio DAC", .usb), expected: .externalSpeakers, basis: .transport),
        Row(label: "USB headset", facts: .fake("b", "USB Headset", .usb), expected: .wiredHeadphones, basis: .name),
        Row(label: "USB-C headphones", facts: .fake("b", "USB-C Headphones", .usb), expected: .wiredHeadphones, basis: .name),
        Row(label: "USB display speakers", facts: .fake("b", "Studio Display Speakers", .usb), expected: .externalSpeakers),
        Row(label: "USB speakerphone with headset in the name (speaker word wins)", facts: .fake("b", "Headset Speakerphone", .usb), expected: .externalSpeakers),
        Row(label: "HDMI TV", facts: .fake("c", "LG TV", .hdmi, channels: 8), expected: .externalSpeakers, basis: .transport),
        Row(label: "DisplayPort monitor", facts: .fake("c", "DELL U2723QE", .displayPort), expected: .externalSpeakers, basis: .transport),
        Row(label: "AirPods, model name plain", facts: .fake("d", "AirPods", .bluetooth, maker: "Apple Inc.", model: "AirPods"), expected: .airPods, family: .standard, basis: .modelName),
        Row(label: "AirPods Pro", facts: .fake("d", "AirPods Pro", .bluetooth, maker: "Apple Inc.", model: "AirPods Pro"), expected: .airPods, family: .pro),
        Row(label: "AirPods Pro 2nd generation", facts: .fake("d", "AirPods Pro", .bluetooth, maker: "Apple Inc.", model: "AirPods Pro (2nd generation)"), expected: .airPods, family: .pro),
        Row(label: "AirPods Max", facts: .fake("d", "AirPods Max", .bluetooth, maker: "Apple Inc.", model: "AirPods Max"), expected: .airPods, family: .max),
        Row(label: "AirPods 3rd generation", facts: .fake("d", "AirPods", .bluetooth, maker: "Apple Inc.", model: "AirPods (3rd generation)"), expected: .airPods, family: .standard),
        Row(label: "AirPods by name only: family not certain", facts: .fake("d", "AirPods Pro", .bluetooth), expected: .airPods, family: nil, basis: .name),
        Row(label: "AirPods renamed with a typographic apostrophe", facts: .fake("d", "Alex\u{2019}s AirPods", .bluetooth, maker: "Apple Inc."), expected: .airPods, family: nil),
        Row(label: "AirPods over Bluetooth LE", facts: .fake("d", "AirPods Pro", .bluetoothLE, maker: "Apple Inc.", model: "AirPods Pro"), expected: .airPods, family: .pro),
        Row(label: "AirPods renamed, model name still says what they are", facts: .fake("d", "My Earbuds", .bluetooth, maker: "Apple Inc.", model: "AirPods Pro"), expected: .airPods, family: .pro, basis: .modelName),
        Row(label: "a third-party device that calls itself AirPods is not AirPods", facts: .fake("d", "AirPods Pro", .bluetooth, maker: "Cheap Audio Ltd"), expected: .unknown, basis: .unrecognised),
        Row(label: "a wired device named AirPods is not AirPods", facts: .fake("d", "AirPods", .usb), expected: .externalSpeakers),
        Row(label: "Bluetooth headphones by model name", facts: .fake("e", "WH-1000XM5", .bluetooth, maker: "Sony"), expected: .bluetoothHeadphones, basis: .name),
        Row(label: "Bluetooth headphones, QuietComfort", facts: .fake("e", "Bose QuietComfort 45", .bluetooth), expected: .bluetoothHeadphones),
        Row(label: "Bluetooth earbuds", facts: .fake("e", "Galaxy Buds2 Pro", .bluetooth), expected: .bluetoothHeadphones),
        Row(label: "Bluetooth headset", facts: .fake("e", "Jabra Elite Headset", .bluetooth), expected: .bluetoothHeadphones),
        Row(label: "Bluetooth headphones, Chinese name", facts: .fake("e", "蓝牙耳机 Pro", .bluetoothLE), expected: .bluetoothHeadphones),
        Row(label: "Beats Studio Buds (Apple maker, not AirPods)", facts: .fake("e", "Beats Studio Buds", .bluetooth, maker: "Apple Inc."), expected: .bluetoothHeadphones),
        Row(label: "Echo Buds are earbuds, not an Echo speaker", facts: .fake("e", "Echo Buds", .bluetooth), expected: .bluetoothHeadphones),
        Row(label: "Bluetooth speaker with a speaker word", facts: .fake("f", "JBL Flip 6", .bluetooth), expected: .externalSpeakers, basis: .name),
        Row(label: "Bluetooth speaker, plain word", facts: .fake("f", "Kitchen Speaker", .bluetooth), expected: .externalSpeakers),
        Row(label: "Bluetooth speaker, Chinese name", facts: .fake("f", "客厅音箱", .bluetooth), expected: .externalSpeakers),
        Row(label: "Beats Pill is a speaker", facts: .fake("f", "Beats Pill", .bluetooth, maker: "Apple Inc."), expected: .externalSpeakers),
        Row(label: "Bluetooth with both kinds of word is not guessed", facts: .fake("g", "Speaker Headset 3", .bluetooth), expected: .unknown, basis: .unrecognised),
        Row(label: "Bluetooth with no word at all is not guessed", facts: .fake("g", "XY-123", .bluetooth), expected: .unknown, basis: .unrecognised),
        Row(label: "AirPlay receiver", facts: .fake("h", "Living Room", .airPlay), expected: .airPlay, basis: .transport),
        Row(label: "aggregate device", facts: .fake("i", "Aggregate Device", .aggregate), expected: .unknown, basis: .unrecognised),
        Row(label: "multi-output device", facts: .fake("i", "Multi-Output Device", .aggregate), expected: .unknown),
        Row(label: "loopback driver", facts: .fake("j", "Loopback Audio", .virtual), expected: .unknown),
        Row(label: "virtual cable driver with a speaker word", facts: .fake("j", "Virtual Speaker 2ch", .virtual), expected: .unknown),
        Row(label: "Thunderbolt dock (a transport the classes do not name)", facts: .fake("k", "Dock Audio", .other), expected: .unknown),
    ]

    @Test(arguments: rows)
    func tableOfDeviceDescriptions(_ row: Row) {
        let result = AudioDeviceClassifier.classify(row.facts)
        #expect(result.deviceClass == row.expected, "\(row.label): \(result)")
        #expect(result.airPodsFamily == row.family, "\(row.label) family")
        if let basis = row.basis { #expect(result.basis == basis, "\(row.label) basis") }
    }

    @Test func theTableHasAtLeastTwentyFiveDescriptions() {
        #expect(Self.rows.count >= 25)
        // Every class the policy can meet is in the table.
        #expect(Set(Self.rows.map(\.expected)) == Set(AudioDeviceClass.allCases))
    }

    @Test func theSameInputsGiveTheSameClassWhateverTheCase() {
        let a = AudioDeviceClassifier.classify(transport: .bluetooth, name: "SOUNDBAR 5")
        let b = AudioDeviceClassifier.classify(transport: .bluetooth, name: "soundbar 5")
        #expect(a == b)
        #expect(a.deviceClass == .externalSpeakers)
    }

    @Test func coreAudioTransportCodesMap() {
        let table: [(String, AudioDeviceTransport)] = [("bltn", .builtIn), ("usb ", .usb), ("blue", .bluetooth), ("blea", .bluetoothLE), ("hdmi", .hdmi),
                                                 ("dprt", .displayPort), ("airp", .airPlay), ("grup", .aggregate), ("virt", .virtual),
                                                 ("thun", .other), ("pci ", .other), ("1394", .other), ("eavb", .other), ("zzzz", .other)]
        for (code, expected) in table { #expect(AudioDeviceTransport(coreAudioCode: AudioDeviceTransport.code(code)) == expected, "\(code)") }
        #expect(AudioDeviceTransport.bluetooth.isWireless && AudioDeviceTransport.bluetoothLE.isWireless && !AudioDeviceTransport.usb.isWireless)
        #expect(AudioDeviceTransport(coreAudioCode: 0) == .other)
    }

    @Test func dataSourceKindCodesMap() {
        #expect(AudioDataSourceKind(kindCode: AudioDeviceTransport.code("ispk")) == .internalSpeaker)
        #expect(AudioDataSourceKind(kindCode: AudioDeviceTransport.code("hdpn")) == .headphones)
        #expect(AudioDataSourceKind(kindCode: AudioDeviceTransport.code("espk")) == .externalSpeaker)
        #expect(AudioDataSourceKind(kindCode: AudioDeviceTransport.code("line")) == .lineOut)
        #expect(AudioDataSourceKind(kindCode: AudioDeviceTransport.code("spdf")) == .digital)
        #expect(AudioDataSourceKind(kindCode: 7) == .other)
    }

    @Test func theMenuOffersTheSixClassesOfTheDesign() {
        #expect(AudioDeviceClass.userChoosable == [.builtInSpeakers, .wiredHeadphones, .bluetoothHeadphones, .airPods, .externalSpeakers, .unknown])
        #expect(AudioDeviceClass.allCases.filter(\.isHeadphone) == [.wiredHeadphones, .bluetoothHeadphones, .airPods])
    }
}

@Suite("Audio device reading to policy facts")
struct AudioDeviceFactsMappingTests {
    @Test func theEffectiveClassAndAKnownChannelCountReachThePolicyFacts() {
        let reading = AudioDeviceReading.fake("uid-1", "Desk speakers", .usb, channels: 6)
        let facts = AudioDeviceFacts(reading: reading, deviceClass: .externalSpeakers)
        #expect(facts.deviceClass == .externalSpeakers && facts.transport == .usb && facts.name == "Desk speakers" && facts.uid == "uid-1")
        #expect(facts.outputChannels == 6 && facts.acceptsMultichannel)
    }

    @Test func zeroChannelsMeansNotKnownAndTheUserClassWins() {
        let reading = AudioDeviceReading.fake("uid-2", "Some TV", .hdmi, channels: 0)
        let facts = AudioDeviceFacts(reading: reading, deviceClass: .unknown)
        #expect(facts.outputChannels == nil, "HDMI with no channel information keeps the transport rule of the policy")
        #expect(facts.acceptsMultichannel)
        #expect(AudioDeviceFacts(reading: reading, deviceClass: .wiredHeadphones).acceptsMultichannel == false)
    }

    @Test func everyTransportOfTheReadingHasAPolicyTitle() {
        for transport in AudioDeviceTransport.allCases {
            let facts = AudioDeviceFacts(deviceClass: .unknown, transport: transport, name: "", uid: "")
            #expect(!facts.transportTitle.isEmpty, "\(transport)")
        }
    }
}
