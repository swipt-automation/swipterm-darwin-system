package main

import (
	"github.com/sagernet/sing/common"
)

const (
	publicFrameworks  = "/System/Library/Frameworks/"
	privateFrameworks = "/System/Library/PrivateFrameworks/"
	coreServices      = publicFrameworks + "CoreServices.framework/Versions/A/"
	hiServices        = publicFrameworks + "ApplicationServices.framework/Versions/A/Frameworks/HIServices.framework/Versions/A/HIServices"
	openScripting     = publicFrameworks + "Carbon.framework/Versions/A/Frameworks/OpenScripting.framework/Versions/A/OpenScripting"
)

var frameworks = common.Map([]wrapper{
	{installName: "/usr/lib/libsqlite3.dylib", links: []string{"Foundation"}},
	{installName: "/usr/lib/swift/libswiftCore.dylib"},
	{installName: "/usr/lib/libDiagnosticMessagesClient.dylib", standalone: true},
	{installName: "/usr/lib/libRosetta.dylib", standalone: true},
	{installName: "/usr/lib/libcryptex.dylib", standalone: true, links: []string{"Foundation"}},
	{installName: "/usr/lib/liboah.dylib", standalone: true},
	{installName: publicFrameworks + "CoreFoundation.framework/Versions/A/CoreFoundation"},
	{
		installName: publicFrameworks + "Foundation.framework/Versions/C/Foundation",
		// Hosts before the Swift overlay of Foundation moved into Foundation.framework have it here.
		reexports: []string{hostPrefix + "/usr/lib/swift/libswiftFoundation.dylib"},
		classes: []string{
			"NSZipFileArchive", "NSXMLNode", "NSXMLElement", "NSXMLDocument", "NSXMLDTD", "NSTask", "NSAppleEventDescriptor",
			"NSAppleEventManager", "NSAppleScript", "NSDistributedLock", "NSDistributedNotificationCenter",
		},
		links:  []string{"CoreFoundation", "libxml2", "libxslt", "libarchive", "libswiftCore", "libswiftDarwin", "libswiftSystem", "libswift_Concurrency"},
		cflags: []string{"-Wno-unused-parameter", "-iwithsysroot/usr/include/libxml2"},
	},
	{
		// Guests that import the Swift overlay from its own library reach the Foundation of the container through it.
		installName: "/usr/lib/swift/libswiftFoundation.dylib",
		standalone:  true,
		reexports: []string{
			publicFrameworks + "Foundation.framework/Versions/C/Foundation",
			hostPrefix + "/usr/lib/swift/libswiftFoundation.dylib",
		},
	},
	{
		installName: publicFrameworks + "UniformTypeIdentifiers.framework/Versions/A/UniformTypeIdentifiers",
		prepare:     writeDeviceModelTypes,
		links:       []string{"Foundation", "CoreFoundation"},
	},
	{
		installName: "/usr/lib/swift/libswiftUniformTypeIdentifiers.dylib",
		standalone:  true,
		reexports: []string{
			publicFrameworks + "UniformTypeIdentifiers.framework/Versions/A/UniformTypeIdentifiers",
			hostPrefix + "/usr/lib/swift/libswiftUniformTypeIdentifiers.dylib",
		},
	},
	{
		installName: privateFrameworks + "UIFoundation.framework/Versions/A/UIFoundation",
		standalone:  true,
		from:        privateFrameworks + "UIFoundation.framework/Versions/A/UIFoundation",
		links:       []string{"Foundation", "CoreFoundation"},
	},
	{
		installName: privateFrameworks + "CollectionViewCore.framework/Versions/A/CollectionViewCore",
		standalone:  true,
		from:        publicFrameworks + "UIKit.framework/UIKit",
	},
	{
		installName: publicFrameworks + "AppKit.framework/Versions/C/AppKit",
		standalone:  true,
		reexports: []string{
			privateFrameworks + "UIFoundation.framework/Versions/A/UIFoundation",
			privateFrameworks + "CollectionViewCore.framework/Versions/A/CollectionViewCore",
			publicFrameworks + "Foundation.framework/Versions/C/Foundation",
			publicFrameworks + "ApplicationServices.framework/Versions/A/ApplicationServices",
		},
		links:   []string{"CoreFoundation", "CoreGraphics", "ImageIO", "CoreServices", "DiskArbitration"},
		cflags:  []string{"-Wno-unused-parameter"},
		ldflags: []string{"UIKit.tbd", "-Wl,-reexported_symbols_list,UIKit.exp"},
	},
	{
		installName: publicFrameworks + "CoreGraphics.framework/Versions/A/CoreGraphics",
		reexports:   []string{hostPrefix + "/usr/lib/swift/libswiftCoreGraphics.dylib"},
		links:       []string{"CoreFoundation"},
	},
	{installName: publicFrameworks + "ImageIO.framework/Versions/A/ImageIO", links: []string{"CoreFoundation", "CoreGraphics"}},
	{installName: publicFrameworks + "ColorSync.framework/Versions/A/ColorSync", links: []string{"Foundation", "CoreFoundation"}},
	{installName: privateFrameworks + "CoreSVG.framework/Versions/A/CoreSVG", links: []string{"CoreFoundation"}},
	{installName: publicFrameworks + "CoreAudio.framework/Versions/A/CoreAudio", links: []string{"CoreFoundation"}},
	{installName: publicFrameworks + "QuartzCore.framework/Versions/A/QuartzCore", links: []string{"Foundation"}},
	{installName: publicFrameworks + "CoreData.framework/Versions/A/CoreData", links: []string{"Foundation"}},
	{installName: publicFrameworks + "SceneKit.framework/Versions/A/SceneKit", links: []string{"CoreFoundation"}},
	{
		installName: privateFrameworks + "CoreThemeDefinition.framework/Versions/A/CoreThemeDefinition",
		links:       []string{"Foundation", "CoreFoundation"},
	},
	{
		installName: privateFrameworks + "CoreUI.framework/Versions/A/CoreUI",
		links:       []string{"Foundation", "CoreFoundation"},
	},
	{
		installName: publicFrameworks + "AudioToolbox.framework/Versions/A/AudioToolbox",
		links:       []string{"CoreAudio", "CoreFoundation"},
		cflags:      []string{"-Wno-deprecated-declarations", "-Wno-unused-parameter"},
	},
	{
		installName: publicFrameworks + "AudioUnit.framework/Versions/A/AudioUnit",
		standalone:  true,
		reexports:   []string{publicFrameworks + "AudioToolbox.framework/Versions/A/AudioToolbox"},
	},
	{
		installName: publicFrameworks + "AVFAudio.framework/Versions/A/AVFAudio",
		classes:     []string{"AVAudioRecorder", "AVAudioApplication", "AVAudioRoutingArbiter"},
		links:       []string{"AudioToolbox", "CoreAudio", "Foundation", "CoreFoundation"},
		cflags:      []string{"-Wno-unguarded-availability-new"},
	},
	{
		installName: publicFrameworks + "AVFoundation.framework/Versions/A/AVFoundation",
		standalone:  true,
		// The host's re-exports its AVFAudio, whose classes the ones of the container precede.
		reexports: []string{
			publicFrameworks + "AVFAudio.framework/Versions/A/AVFAudio",
			hostPrefix + publicFrameworks + "AVFoundation.framework/Versions/A/AVFoundation",
			hostPrefix + "/usr/lib/swift/libswiftAVFoundation.dylib",
		},
		classes: []string{
			"AVCaptureDevice", "AVCaptureDeviceDiscoverySession", "AVCaptureDeviceInput", "AVCaptureInput",
			"AVCaptureInputPort", "AVCaptureConnection", "AVCaptureAudioChannel", "AVCaptureSession",
			"AVCaptureOutput", "AVCaptureAudioDataOutput", "AVCaptureFileOutput", "AVCaptureMovieFileOutput",
			"AVCaptureAudioFileOutput", "AVCaptureAudioPreviewOutput",
		},
		links:  []string{"AVFAudio", "AudioToolbox", "CoreAudio", "CoreMedia", "Foundation", "CoreFoundation"},
		cflags: []string{"-Wno-unguarded-availability-new", "-Wno-deprecated-declarations"},
	},
	{
		installName: publicFrameworks + "CoreML.framework/Versions/A/CoreML",
		reexports:   []string{hostPrefix + "/usr/lib/swift/libswiftCoreML.dylib"},
	},
	{installName: publicFrameworks + "Metal.framework/Versions/A/Metal", links: []string{"Foundation", "CoreFoundation"}},
	{installName: publicFrameworks + "SystemConfiguration.framework/Versions/A/SystemConfiguration", links: []string{"CoreFoundation"}},
	{
		installName: publicFrameworks + "SecurityFoundation.framework/Versions/A/SecurityFoundation",
		standalone:  true,
		reexports:   []string{publicFrameworks + "Security.framework/Versions/A/Security"},
		classes:     []string{"SFCertificateData"},
		links:       []string{"Foundation", "CoreFoundation"},
	},
	{
		installName: publicFrameworks + "DiskArbitration.framework/Versions/A/DiskArbitration",
		standalone:  true,
		links:       []string{"Foundation", "CoreFoundation"},
	},
	{
		// macOS's also has the interface of MIT Kerberos.
		installName: publicFrameworks + "Kerberos.framework/Versions/A/Kerberos",
		standalone:  true,
		from:        publicFrameworks + "GSS.framework/Versions/A/GSS",
		links:       []string{"GSS"},
	},
	{
		installName: publicFrameworks + "ServiceManagement.framework/Versions/A/ServiceManagement",
		standalone:  true,
		classes:     []string{"SMAppService"},
		links:       []string{"Foundation", "CoreFoundation"},
		cflags:      []string{"-Wno-deprecated-declarations"},
	},
	{installName: privateFrameworks + "AppServerSupport.framework/Versions/A/AppServerSupport", classes: []string{"OSLaunchdDomain", "OSLaunchdJob", "OSLaunchdJobInfo", "OSLaunchdJobExitStatus"}, links: []string{"Foundation"}},
	{installName: privateFrameworks + "AppleSystemInfo.framework/Versions/A/AppleSystemInfo", standalone: true, links: []string{"CoreFoundation", "IOKit"}},
	{installName: privateFrameworks + "AuthKit.framework/Versions/A/AuthKit", links: []string{"Foundation"}},
	{
		installName: privateFrameworks + "ConfigurationProfiles.framework/Versions/A/ConfigurationProfiles",
		standalone:  true,
		links:       []string{"Foundation", "CoreFoundation", "Security"},
		cflags:      []string{"-Wno-deprecated-declarations"},
	},
	{installName: privateFrameworks + "CrashReporterSupport.framework/Versions/A/CrashReporterSupport", links: []string{"Foundation"}},
	{installName: privateFrameworks + "DiskImages2.framework/Versions/A/DiskImages2", classes: []string{"DIAttachedDeviceInfo"}, links: []string{"Foundation"}},
	{
		installName: privateFrameworks + "DiskManagement.framework/Versions/A/DiskManagement",
		standalone:  true,
		links:       []string{"DiskArbitration", "Security", "Foundation", "CoreFoundation"},
	},
	{installName: privateFrameworks + "GRDBInternal.framework/Versions/A/GRDBInternal", links: []string{"Foundation", "CoreFoundation", "libswiftCore"}},
	{installName: privateFrameworks + "IOPlatformPluginFamily.framework/Versions/A/IOPlatformPluginFamily", standalone: true},
	{installName: privateFrameworks + "IconServices.framework/Versions/A/IconServices", links: []string{"Foundation", "CoreFoundation", "CoreGraphics", "ImageIO"}},
	{installName: privateFrameworks + "MobileAsset.framework/Versions/A/MobileAsset", classes: []string{"MAAsset", "MAAssetQuery"}, links: []string{"Foundation"}},
	{
		installName: privateFrameworks + "PackageKit.framework/Versions/A/PackageKit",
		standalone:  true,
		links:       []string{"Foundation", "CoreServices", "CoreFoundation", "Security", "libxar", "libcompression"},
		archives:    true,
		cflags:      []string{"-Wno-deprecated-declarations"},
	},
	{
		installName: privateFrameworks + "RemoteServiceDiscovery.framework/Versions/A/RemoteServiceDiscovery",
		standalone:  true,
		classes:     []string{"OS_remote_device", "OS_remote_service", "OS_remote_device_browser"},
		links:       []string{"Foundation", "CoreFoundation"},
	},
	{installName: privateFrameworks + "RemoteXPC.framework/Versions/A/RemoteXPC"},
	{installName: privateFrameworks + "SystemPolicy.framework/Versions/A/SystemPolicy", standalone: true, links: []string{"Foundation"}},
	{installName: privateFrameworks + "StorageKit.framework/Versions/A/StorageKit", standalone: true, links: []string{"Foundation"}},
	{installName: privateFrameworks + "TCC.framework/Versions/A/TCC", links: []string{"CoreFoundation"}},
	{installName: privateFrameworks + "login.framework/Versions/A/login", standalone: true},

	// The umbrella frameworks of macOS and the libraries below them, which iOS has at other names or not at all.
	{
		installName: publicFrameworks + "System.framework/Versions/B/System",
		standalone:  true,
		reexports:   []string{"/usr/lib/libSystem.B.dylib"},
	},
	{
		installName: publicFrameworks + "IOKit.framework/Versions/A/IOKit",
		from:        publicFrameworks + "SystemConfiguration.framework/Versions/A/SystemConfiguration",
		symbols:     []string{"_SCDynamicStoreCopyValue", "_SCDynamicStoreCreate", "_SCDynamicStoreSetNotificationKeys"},
		links:       []string{"CoreFoundation"},
	},
	{
		installName: coreServices + "CoreServices",
		standalone:  true,
		reexports: []string{
			subframework("CoreServices", "FSEvents"),
			subframework("CoreServices", "CarbonCore"),
			subframework("CoreServices", "Metadata"),
			subframework("CoreServices", "OSServices"),
			subframework("CoreServices", "AE"),
			subframework("CoreServices", "LaunchServices"),
			hostPrefix + publicFrameworks + "CFNetwork.framework/Versions/A/CFNetwork",
			publicFrameworks + "CoreFoundation.framework/Versions/A/CoreFoundation",
		},
		ldflags: []string{"-Wl,-reexported_symbols_list,math.exp"},
	},
	coreServicesPart("FSEvents"),
	coreServicesPart("CarbonCore"),
	coreServicesPart("OSServices"),
	coreServicesPart("AE"),
	coreServicesPart("LaunchServices", "Security", "CarbonCore"),
	coreServicesPart("Metadata", "FSEvents", "LaunchServices"),
	{
		installName: hiServices,
		standalone:  true,
		from:        privateFrameworks + "AXRuntime.framework/AXRuntime",
		symbols: []string{
			"_AXObserverAddNotification", "_AXObserverCreate", "_AXObserverGetRunLoopSource", "_AXObserverRemoveNotification",
			"_AXUIElementCopyAttributeValue", "_AXUIElementCopyMultipleAttributeValues", "_AXUIElementCopyParameterizedAttributeValue",
			"_AXUIElementCreateSystemWide", "_AXUIElementGetPid", "_AXUIElementGetTypeID", "_AXUIElementPerformAction",
			"_AXUIElementSetAttributeValue", "_AXValueCreate", "_AXValueGetType", "_AXValueGetTypeID", "_AXValueGetValue",
		},
		links: []string{"CoreFoundation"},
	},
	{
		installName: publicFrameworks + "ApplicationServices.framework/Versions/A/ApplicationServices",
		standalone:  true,
		reexports: []string{
			publicFrameworks + "ColorSync.framework/Versions/A/ColorSync",
			publicFrameworks + "CoreGraphics.framework/Versions/A/CoreGraphics",
			coreServices + "CoreServices",
			publicFrameworks + "CoreText.framework/Versions/A/CoreText",
			publicFrameworks + "ImageIO.framework/Versions/A/ImageIO",
			hiServices,
		},
	},
	relocated("ApplicationServices", "ColorSync"),
	relocated("ApplicationServices", "CoreGraphics"),
	relocated("ApplicationServices", "CoreText"),
	relocated("ApplicationServices", "ImageIO"),
	relocated("AVFoundation", "AVFAudio"),
	{installName: openScripting, standalone: true, links: []string{"CoreServices", "Foundation", "CoreFoundation"}},
	{
		installName: publicFrameworks + "Carbon.framework/Versions/A/Carbon",
		standalone:  true,
		reexports:   []string{publicFrameworks + "ApplicationServices.framework/Versions/A/ApplicationServices", openScripting},
	},
	{
		installName: publicFrameworks + "Cocoa.framework/Versions/A/Cocoa",
		standalone:  true,
		reexports: []string{
			publicFrameworks + "AppKit.framework/Versions/C/AppKit",
			publicFrameworks + "CoreData.framework/Versions/A/CoreData",
			publicFrameworks + "Foundation.framework/Versions/C/Foundation",
		},
	},
	{
		installName: publicFrameworks + "QuickLookUI.framework/Versions/A/QuickLookUI",
		standalone:  true,
		reexports:   []string{publicFrameworks + "QuickLook.framework/Versions/A/QuickLook"},
	},
	{
		installName: subframework("Quartz", "ImageKit"),
		standalone:  true,
		links:       []string{"AppKit", "Foundation", "CoreFoundation"},
	},
	{
		installName: subframework("Quartz", "QuartzComposer"),
		standalone:  true,
		links:       []string{"AppKit", "Foundation"},
	},
	relocated("Quartz", "PDFKit"),
	relocated("Quartz", "QuickLookUI"),
	{
		installName: publicFrameworks + "Quartz.framework/Versions/A/Quartz",
		standalone:  true,
		reexports: []string{
			subframework("Quartz", "ImageKit"),
			subframework("Quartz", "QuartzComposer"),
			publicFrameworks + "PDFKit.framework/Versions/A/PDFKit",
			publicFrameworks + "QuartzCore.framework/Versions/A/QuartzCore",
			publicFrameworks + "QuickLookUI.framework/Versions/A/QuickLookUI",
		},
	},
	{installName: publicFrameworks + "AddressBook.framework/Versions/A/AddressBook", links: []string{"AppKit", "Foundation"}},
	{installName: publicFrameworks + "ExecutionPolicy.framework/Versions/A/ExecutionPolicy", standalone: true, links: []string{"Foundation"}},
	{installName: publicFrameworks + "OSLog.framework/Versions/A/OSLog", links: []string{"Foundation"}},
	{installName: publicFrameworks + "ScriptingBridge.framework/Versions/A/ScriptingBridge", standalone: true, links: []string{"CoreServices", "Foundation", "CoreFoundation"}},
	{installName: publicFrameworks + "AppleScriptKit.framework/Versions/A/AppleScriptKit", standalone: true, links: []string{"Foundation"}},
	{installName: publicFrameworks + "Automator.framework/Versions/A/Automator", standalone: true, links: []string{"AppKit", "Foundation"}},
	{installName: publicFrameworks + "DiscRecording.framework/Versions/A/DiscRecording", standalone: true, links: []string{"Foundation"}},
	{installName: publicFrameworks + "OSAKit.framework/Versions/A/OSAKit", standalone: true, links: []string{"AppKit", "Foundation"}},
	{
		installName: publicFrameworks + "CoreMIDIServer.framework/Versions/A/CoreMIDIServer",
		standalone:  true,
		reexports:   []string{publicFrameworks + "CoreMIDI.framework/Versions/A/CoreMIDI"},
	},
	{
		installName: publicFrameworks + "IOBluetooth.framework/Versions/A/IOBluetooth",
		standalone:  true,
		reexports:   []string{publicFrameworks + "CoreBluetooth.framework/Versions/A/CoreBluetooth"},
	},
}, wrapper.pkg)

func subframework(umbrella string, name string) string {
	return publicFrameworks + umbrella + ".framework/Versions/A/Frameworks/" + name + ".framework/Versions/A/" + name
}

// relocated is a framework that macOS also has below an umbrella framework.
func relocated(umbrella string, name string) wrapper {
	return wrapper{
		installName: subframework(umbrella, name),
		standalone:  true,
		forwards:    true,
		reexports:   []string{publicFrameworks + name + ".framework/Versions/A/" + name},
	}
}

// coreServicesPart is a framework of macOS's CoreServices, whose interfaces are all in CoreServices itself on iOS.
func coreServicesPart(name string, links ...string) wrapper {
	return wrapper{
		installName: subframework("CoreServices", name),
		standalone:  true,
		from:        coreServices + "CoreServices",
		links:       append(links, "Foundation", "CoreFoundation"),
		ldflags:     []string{"-F" + coreServices + "Frameworks", "-Wl,-umbrella,CoreServices"},
	}
}
