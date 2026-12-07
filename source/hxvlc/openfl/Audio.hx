package hxvlc.openfl;

import cpp.CastCharStar;
import cpp.Float32;
import cpp.Int16;
import cpp.Pointer;
import cpp.RawConstPointer;
import cpp.RawPointer;
import cpp.SSizeT;
import cpp.SizeT;
import cpp.Stdlib;
import cpp.UInt32;
import cpp.UInt64;
import cpp.UInt8;
import haxe.Int64;
import haxe.MainLoop;
import haxe.io.Bytes;
import haxe.io.BytesData;
import haxe.io.BytesInput;
import hxvlc.externs.LibVLC;
import hxvlc.externs.Types;
import hxvlc.util.Handle;
import hxvlc.util.Stats;
import hxvlc.util.TrackDescription;
import hxvlc.util.Util;
import hxvlc.util.macros.DefineMacro;
import lime.app.Event;
import lime.app.Application;
import lime.utils.UInt8Array;
import lime.system.System;
import sys.thread.Mutex;
import sys.thread.Thread;
import Sys;

using cpp.NativeArray;

#if lime_openal
import lime.media.openal.AL;
import lime.media.openal.ALBuffer;
import lime.media.openal.ALSource;
#end

/** This class is an audio player that uses LibVLC. */
@:access(haxe.io.Bytes)
@:cppFileCode('
#include <vlc/vlc.h>
#include <atomic>
#include <cstdint>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <utility>
#include <vector>

struct HxvlcAudioGcFreeGuard
{
	HxvlcAudioGcFreeGuard() { __hxcpp_enter_gc_free_zone(); }
	~HxvlcAudioGcFreeGuard() { __hxcpp_exit_gc_free_zone(); }
};

struct HxvlcAudioEsEvent
{
	int kind = 0; // 0 = added, 1 = deleted, 2 = selected
	int type = 0;
	int id = 0;
};

enum HxvlcAudioEventBits : uint32_t
{
	HXVLC_AEVT_OPENING         = 1u << 0,
	HXVLC_AEVT_PLAYING         = 1u << 1,
	HXVLC_AEVT_STOPPED         = 1u << 2,
	HXVLC_AEVT_PAUSED          = 1u << 3,
	HXVLC_AEVT_END_REACHED     = 1u << 4,
	HXVLC_AEVT_ERROR           = 1u << 5,
	HXVLC_AEVT_MEDIA_CHANGED   = 1u << 6,
	HXVLC_AEVT_CORKED          = 1u << 7,
	HXVLC_AEVT_UNCORKED        = 1u << 8,
	HXVLC_AEVT_TIME_CHANGED    = 1u << 9,
	HXVLC_AEVT_POS_CHANGED     = 1u << 10,
	HXVLC_AEVT_LEN_CHANGED     = 1u << 11,
	HXVLC_AEVT_CHAPTER_CHANGED = 1u << 12,
	HXVLC_AEVT_PARSED_CHANGED  = 1u << 13,
	HXVLC_AEVT_META_CHANGED    = 1u << 14,
	HXVLC_AEVT_ES_CHANGED      = 1u << 15
};

struct HxvlcAudioNativeBridge
{
	std::atomic<bool> closing{false};
	std::atomic<bool> stopping{false};

	std::mutex ownerMutex;
	void *owner = nullptr;

	// Pure C++ event queue / atomic bitmask (zero NativeAttach, zero MainLoop closures).
	std::atomic<uint32_t> eventMask{0};
	std::atomic<int64_t> lastTime{0};
	std::atomic<float> lastPosition{0.0f};
	std::atomic<int64_t> lastLength{0};
	std::atomic<int> lastChapter{0};
	std::atomic<int> lastParsedStatus{0};

	std::mutex eventMutex;
	std::string lastError;
	std::vector<HxvlcAudioEsEvent> esEvents;
};

static inline void *hxvlc_audio_bridge_create(void *owner)
{
	auto *holder = new std::shared_ptr<HxvlcAudioNativeBridge>(std::make_shared<HxvlcAudioNativeBridge>());
	(*holder)->owner = owner;
	return static_cast<void *>(holder);
}

static inline void *hxvlc_audio_bridge_raw(void *handle)
{
	if (!handle)
		return nullptr;
	return static_cast<void *>(static_cast<std::shared_ptr<HxvlcAudioNativeBridge> *>(handle)->get());
}

static inline void hxvlc_audio_bridge_set_stopping(void *handle, bool val)
{
	if (!handle)
		return;
	auto &bridge = *static_cast<std::shared_ptr<HxvlcAudioNativeBridge> *>(handle);
	bridge->stopping.store(val, std::memory_order_release);
}

static inline bool hxvlc_audio_bridge_is_stopping(void *handle)
{
	if (!handle)
		return true;
	auto &bridge = *static_cast<std::shared_ptr<HxvlcAudioNativeBridge> *>(handle);
	return bridge->closing.load(std::memory_order_acquire) || bridge->stopping.load(std::memory_order_acquire);
}

static inline void hxvlc_audio_bridge_begin_close(void *handle)
{
	if (!handle)
		return;
	auto &bridge = *static_cast<std::shared_ptr<HxvlcAudioNativeBridge> *>(handle);
	bridge->closing.store(true, std::memory_order_release);
	bridge->stopping.store(true, std::memory_order_release);
	{
		HxvlcAudioGcFreeGuard gcGuard;
		std::lock_guard<std::mutex> lk(bridge->ownerMutex);
		bridge->owner = nullptr;
	}
	bridge->eventMask.store(0, std::memory_order_release);
}

static inline void hxvlc_audio_bridge_stop_mp(libvlc_media_player_t *mp)
{
	if (!mp)
		return;
	HxvlcAudioGcFreeGuard gcGuard;
	libvlc_media_player_stop(mp);
}

static inline void hxvlc_audio_bridge_set_media(libvlc_media_player_t *mp, libvlc_media_t *media)
{
	if (!mp)
		return;
	HxvlcAudioGcFreeGuard gcGuard;
	libvlc_media_player_set_media(mp, media);
}

static inline void hxvlc_audio_bridge_teardown_async(libvlc_media_player_t *mp, void *handle)
{
	std::shared_ptr<HxvlcAudioNativeBridge> bridge;
	if (handle)
	{
		auto *holder = static_cast<std::shared_ptr<HxvlcAudioNativeBridge> *>(handle);
		bridge = std::move(*holder);
		delete holder;
	}

	if (!mp)
		return;

	// Run libvlc_media_player_stop + release off the main thread so rapid Freeplay song
	// switching never stalls the UI or deadlocks HXCPP GC against VLC audio callbacks.
	try
	{
		std::thread([mp, bridge]() mutable {
			libvlc_media_player_stop(mp);
			libvlc_audio_set_callbacks(mp, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr);
			libvlc_audio_set_volume_callback(mp, nullptr);
			libvlc_audio_set_format_callbacks(mp, nullptr, nullptr);
			libvlc_media_player_release(mp);
		}).detach();
	}
	catch (...)
	{
		HxvlcAudioGcFreeGuard gcGuard;
		libvlc_media_player_stop(mp);
		libvlc_audio_set_callbacks(mp, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr);
		libvlc_audio_set_volume_callback(mp, nullptr);
		libvlc_audio_set_format_callbacks(mp, nullptr, nullptr);
		libvlc_media_player_release(mp);
	}
}

static void hxvlc_audio_event_callback(const libvlc_event_t *p_event, void *p_data)
{
	if (!p_event || !p_data)
		return;

	auto *bridge = static_cast<HxvlcAudioNativeBridge *>(p_data);
	if (bridge->closing.load(std::memory_order_acquire))
		return;

	switch (p_event->type)
	{
		case libvlc_MediaPlayerOpening:
			bridge->eventMask.fetch_or(HXVLC_AEVT_OPENING, std::memory_order_release);
			break;
		case libvlc_MediaPlayerPlaying:
			bridge->eventMask.fetch_or(HXVLC_AEVT_PLAYING, std::memory_order_release);
			break;
		case libvlc_MediaPlayerStopped:
			bridge->eventMask.fetch_or(HXVLC_AEVT_STOPPED, std::memory_order_release);
			break;
		case libvlc_MediaPlayerPaused:
			bridge->eventMask.fetch_or(HXVLC_AEVT_PAUSED, std::memory_order_release);
			break;
		case libvlc_MediaPlayerEndReached:
			bridge->eventMask.fetch_or(HXVLC_AEVT_END_REACHED, std::memory_order_release);
			break;
		case libvlc_MediaPlayerEncounteredError:
		{
			const char *err = libvlc_errmsg();
			{
				std::lock_guard<std::mutex> lk(bridge->eventMutex);
				bridge->lastError = (err && err[0]) ? std::string(err) : std::string("Unknown error");
			}
			bridge->eventMask.fetch_or(HXVLC_AEVT_ERROR, std::memory_order_release);
			break;
		}
		case libvlc_MediaPlayerMediaChanged:
			bridge->eventMask.fetch_or(HXVLC_AEVT_MEDIA_CHANGED, std::memory_order_release);
			break;
		case libvlc_MediaPlayerESAdded:
		case libvlc_MediaPlayerESDeleted:
		case libvlc_MediaPlayerESSelected:
		{
			HxvlcAudioEsEvent ev;
			ev.kind = (p_event->type == libvlc_MediaPlayerESAdded) ? 0 :
				((p_event->type == libvlc_MediaPlayerESDeleted) ? 1 : 2);
			ev.type = static_cast<int>(p_event->u.media_player_es_changed.i_type);
			ev.id = p_event->u.media_player_es_changed.i_id;
			{
				std::lock_guard<std::mutex> lk(bridge->eventMutex);
				if (bridge->esEvents.size() < 64)
					bridge->esEvents.push_back(ev);
			}
			bridge->eventMask.fetch_or(HXVLC_AEVT_ES_CHANGED, std::memory_order_release);
			break;
		}
		case libvlc_MediaPlayerCorked:
			bridge->eventMask.fetch_or(HXVLC_AEVT_CORKED, std::memory_order_release);
			break;
		case libvlc_MediaPlayerUncorked:
			bridge->eventMask.fetch_or(HXVLC_AEVT_UNCORKED, std::memory_order_release);
			break;
		case libvlc_MediaPlayerTimeChanged:
			bridge->lastTime.store(p_event->u.media_player_time_changed.new_time, std::memory_order_relaxed);
			bridge->eventMask.fetch_or(HXVLC_AEVT_TIME_CHANGED, std::memory_order_release);
			break;
		case libvlc_MediaPlayerPositionChanged:
			bridge->lastPosition.store(p_event->u.media_player_position_changed.new_position, std::memory_order_relaxed);
			bridge->eventMask.fetch_or(HXVLC_AEVT_POS_CHANGED, std::memory_order_release);
			break;
		case libvlc_MediaPlayerLengthChanged:
			bridge->lastLength.store(p_event->u.media_player_length_changed.new_length, std::memory_order_relaxed);
			bridge->eventMask.fetch_or(HXVLC_AEVT_LEN_CHANGED, std::memory_order_release);
			break;
		case libvlc_MediaPlayerChapterChanged:
			bridge->lastChapter.store(p_event->u.media_player_chapter_changed.new_chapter, std::memory_order_relaxed);
			bridge->eventMask.fetch_or(HXVLC_AEVT_CHAPTER_CHANGED, std::memory_order_release);
			break;
		case libvlc_MediaParsedChanged:
			bridge->lastParsedStatus.store(p_event->u.media_parsed_changed.new_status, std::memory_order_relaxed);
			bridge->eventMask.fetch_or(HXVLC_AEVT_PARSED_CHANGED, std::memory_order_release);
			break;
		case libvlc_MediaMetaChanged:
			bridge->eventMask.fetch_or(HXVLC_AEVT_META_CHANGED, std::memory_order_release);
			break;
		default:
			break;
	}
}
')
@:cppNamespaceCode('
static int media_open(void *opaque, void **datap, uint64_t *sizep)
{
	if (!opaque || !datap || !sizep)
		return -1;

	(*datap) = opaque;

	auto *bridge = static_cast<::HxvlcAudioNativeBridge *>(opaque);
	if (bridge->closing.load(std::memory_order_acquire))
		return -1;

	std::lock_guard<std::mutex> lock(bridge->ownerMutex);
	if (bridge->closing.load(std::memory_order_acquire) || !bridge->owner)
		return -1;

	hx::NativeAttach nativeAttach;
	return reinterpret_cast<Audio_obj *>(bridge->owner)->mediaOpen(sizep);
}

static ssize_t media_read(void *opaque, unsigned char *buf, size_t len)
{
	if (!opaque)
		return -1;

	auto *bridge = static_cast<::HxvlcAudioNativeBridge *>(opaque);
	if (bridge->closing.load(std::memory_order_acquire))
		return 0;

	std::lock_guard<std::mutex> lock(bridge->ownerMutex);
	if (bridge->closing.load(std::memory_order_acquire) || !bridge->owner)
		return 0;

	hx::NativeAttach nativeAttach;
	return reinterpret_cast<Audio_obj *>(bridge->owner)->mediaRead(buf, len);
}

static int media_seek(void *opaque, uint64_t offset)
{
	if (!opaque)
		return -1;

	auto *bridge = static_cast<::HxvlcAudioNativeBridge *>(opaque);
	if (bridge->closing.load(std::memory_order_acquire))
		return -1;

	std::lock_guard<std::mutex> lock(bridge->ownerMutex);
	if (bridge->closing.load(std::memory_order_acquire) || !bridge->owner)
		return -1;

	hx::NativeAttach nativeAttach;
	return reinterpret_cast<Audio_obj *>(bridge->owner)->mediaSeek(offset);
}

static void audio_play(void *data, const void *samples, unsigned count, int64_t pts)
{
	if (!data)
		return;

	auto *bridge = static_cast<::HxvlcAudioNativeBridge *>(data);
	if (bridge->closing.load(std::memory_order_acquire) || bridge->stopping.load(std::memory_order_acquire))
		return;

	std::lock_guard<std::mutex> lock(bridge->ownerMutex);
	if (bridge->closing.load(std::memory_order_acquire) || bridge->stopping.load(std::memory_order_acquire) || !bridge->owner)
		return;

	hx::NativeAttach nativeAttach;
	reinterpret_cast<Audio_obj *>(bridge->owner)->audioPlay((unsigned char *)samples, count, pts);
}

static void audio_resume(void *data, int64_t pts)
{
	if (!data)
		return;

	auto *bridge = static_cast<::HxvlcAudioNativeBridge *>(data);
	if (bridge->closing.load(std::memory_order_acquire))
		return;

	std::lock_guard<std::mutex> lock(bridge->ownerMutex);
	if (bridge->closing.load(std::memory_order_acquire) || !bridge->owner)
		return;

	hx::NativeAttach nativeAttach;
	reinterpret_cast<Audio_obj *>(bridge->owner)->audioResume(pts);
}

static void audio_pause(void *data, int64_t pts)
{
	if (!data)
		return;

	auto *bridge = static_cast<::HxvlcAudioNativeBridge *>(data);
	if (bridge->closing.load(std::memory_order_acquire))
		return;

	std::lock_guard<std::mutex> lock(bridge->ownerMutex);
	if (bridge->closing.load(std::memory_order_acquire) || !bridge->owner)
		return;

	hx::NativeAttach nativeAttach;
	reinterpret_cast<Audio_obj *>(bridge->owner)->audioPause(pts);
}

static void audio_flush(void *data, int64_t pts)
{
	if (!data)
		return;

	auto *bridge = static_cast<::HxvlcAudioNativeBridge *>(data);
	if (bridge->closing.load(std::memory_order_acquire))
		return;

	std::lock_guard<std::mutex> lock(bridge->ownerMutex);
	if (bridge->closing.load(std::memory_order_acquire) || !bridge->owner)
		return;

	hx::NativeAttach nativeAttach;
	reinterpret_cast<Audio_obj *>(bridge->owner)->audioFlush(pts);
}

static int audio_setup(void **data, char *format, unsigned *rate, unsigned *channels)
{
	if (!data || !*data)
		return 1;

	auto *bridge = static_cast<::HxvlcAudioNativeBridge *>(*data);
	if (bridge->closing.load(std::memory_order_acquire))
		return 1;

	std::lock_guard<std::mutex> lock(bridge->ownerMutex);
	if (bridge->closing.load(std::memory_order_acquire) || !bridge->owner)
		return 1;

	hx::NativeAttach nativeAttach;
	return reinterpret_cast<Audio_obj *>(bridge->owner)->audioSetup(format, rate, channels);
}

static void audio_set_volume(void *data, float volume, bool mute)
{
	if (!data)
		return;

	auto *bridge = static_cast<::HxvlcAudioNativeBridge *>(data);
	if (bridge->closing.load(std::memory_order_acquire))
		return;

	std::lock_guard<std::mutex> lock(bridge->ownerMutex);
	if (bridge->closing.load(std::memory_order_acquire) || !bridge->owner)
		return;

	hx::NativeAttach nativeAttach;
	reinterpret_cast<Audio_obj *>(bridge->owner)->audioSetVolume(volume, mute);
}
')
class Audio extends openfl.events.EventDispatcher
{
	#if lime_openal
	/** The number of buffers used for the buffer pool. */
	@:noCompletion
	private static final MAX_AUDIO_BUFFER_COUNT:Int = DefineMacro.getInt('HXVLC_MAX_AUDIO_BUFFER_COUNT', 16);

	@:noCompletion
	private static final MIN_START_QUEUED_BUFFERS:Int = DefineMacro.getInt('HXVLC_MIN_START_QUEUED_BUFFERS', 3);

	@:noCompletion
	private static final MAX_START_WAIT_MS:Int = DefineMacro.getInt('HXVLC_MAX_START_WAIT_MS', 60);

	/** Synchronization start time in milliseconds. If -1, synchronization is disabled. */
	public var syncStartTime:Float = -1;

	@:noCompletion
	private var _syncStartPts:Int64 = -1;

	@:noCompletion
	private var _startRequestedAt:Float = -1;
	#end

	/**
	 * Regular expression used to validate the structure of a URL.
	 */
	@:noCompletion
	private static final URL_VERIFICATION_REGEX:EReg = ~/^[a-zA-Z][a-zA-Z\d+\-.]*:\/\/[^\s]*$/;

	/** The media resource locator (MRL). */
	public var mrl(get, never):Null<String>;

	/** Statistics related to the media. */
	public var stats(get, never):Null<Stats>;

	/** Duration of the media in microseconds. */
	public var duration(get, never):Int64;

	/** Indicates whether the media is currently playing. */
	public var isPlaying(get, never):Bool;

	/** Length of the media in miliseconds. */
	public var length(get, never):Int64;

	/** Current time position in the media in miliseconds. */
	public var time(get, set):Int64;

	/** Current playback position as a percentage (0.0 to 1.0). */
	public var position(get, set):Single;

	/** Current chapter of the media. */
	public var chapter(get, set):Int;

	/** Total number of chapters in the media. */
	public var chapterCount(get, never):Int;

	/** Playback rate of the media. */
	public var rate(get, set):Single;

	/** Indicates whether seeking is supported. */
	public var isSeekable(get, never):Bool;

	/** Indicates whether pausing is supported. */
	public var canPause(get, never):Bool;

	/** Volume level (0.0 to 1.0). */
	public var volume(get, set):Single;

	/**
	 * Multiplier applied to the volume when this Audio instance is part of an AudioGroup.
	 */
	public var groupVolume:Single = 1.0;

	/** Role of the media. */
	public var role(get, set):UInt;

	/** Total number of available audio tracks. */
	public var audioTrackCount(get, never):Int;

	/** Selected audio track. */
	public var audioTrack(get, set):Int;

	/** Audio delay in microseconds. */
	public var audioDelay(get, set):Int64;

	/** Event triggered when the media is opening. */
	public var onOpening(default, null):Event<Void->Void> = new Event<Void->Void>();

	/** Event triggered when playback starts. */
	public var onPlaying(default, null):Event<Void->Void> = new Event<Void->Void>();

	/** Event triggered when playback stops. */
	public var onStopped(default, null):Event<Void->Void> = new Event<Void->Void>();

	/** Event triggered when playback is paused. */
	public var onPaused(default, null):Event<Void->Void> = new Event<Void->Void>();

	/** Event triggered when the end of the media is reached. */
	public var onEndReached(default, null):Event<Void->Void> = new Event<Void->Void>();

	/** Event triggered when an error occurs. */
	public var onEncounteredError(default, null):Event<String->Void> = new Event<String->Void>();

	/** Event triggered when the media changes. */
	public var onMediaChanged(default, null):Event<Void->Void> = new Event<Void->Void>();

	/** Event triggered when a new Elementary Stream (ES) is added. */
	public var onESAdded(default, null):Event<Int->Int->Void> = new Event<Int->Int->Void>();

	/** Event triggered when an Elementary Stream (ES) is deleted. */
	public var onESDeleted(default, null):Event<Int->Int->Void> = new Event<Int->Int->Void>();

	/** Event triggered when an Elementary Stream (ES) is selected. */
	public var onESSelected(default, null):Event<Int->Int->Void> = new Event<Int->Int->Void>();

	/** Event triggered when the media is corked. */
	public var onCorked(default, null):Event<Void->Void> = new Event<Void->Void>();

	/** Event triggered when the media is uncorked. */
	public var onUncorked(default, null):Event<Void->Void> = new Event<Void->Void>();

	/** Event triggered when the time changes. */
	public var onTimeChanged(default, null):Event<Int64->Void> = new Event<Int64->Void>();

	/** Event triggered when the position changes. */
	public var onPositionChanged(default, null):Event<Single->Void> = new Event<Single->Void>();

	/** Event triggered when the length changes. */
	public var onLengthChanged(default, null):Event<Int64->Void> = new Event<Int64->Void>();

	/** Event triggered when the chapter changes. */
	public var onChapterChanged(default, null):Event<Int->Void> = new Event<Int->Void>();

	/** Event triggered when the media metadata changes. */
	public var onMediaMetaChanged(default, null):Event<Void->Void> = new Event<Void->Void>();

	/** Event triggered when the media is parsed. */
	public var onMediaParsedChanged(default, null):Event<Int->Void> = new Event<Int->Void>();

	@:noCompletion
	private final mediaMutex:Mutex = new Mutex();

	@:noCompletion
	private final lifecycleMutex:Mutex = new Mutex();

	#if lime_openal
	@:noCompletion
	private final alMutex:Mutex = new Mutex();
	#end

	@:noCompletion
	private var mediaInput:Null<BytesInput>;

	@:noCompletion
	private var mediaPlayer:Null<Pointer<LibVLC_Media_Player_T>>;

	@:noCompletion
	private var _closing:Bool = false;

	@:noCompletion
	private var _disposed:Bool = false;

	@:noCompletion
	private var _novaNativeCallbackPinned:Bool = false;

	@:noCompletion
	private var _novaNativeCallbackContext:RawPointer<cpp.Void> = untyped NULL;

	@:noCompletion
	private var _nativeBridgeHandle:RawPointer<cpp.Void> = untyped NULL;

	@:noCompletion
	private var _appUpdateAttached:Bool = false;

	@:noCompletion
	private var _cachedTime:Int64 = -1;

	@:noCompletion
	private var _cachedTimestamp:Float = 0;

	#if lime_openal
	@:noCompletion
	private var alUseEXTFLOAT32:Null<Bool>;

	@:noCompletion
	private var alUseEXTMCFORMATS:Null<Bool>;

	@:noCompletion
	private var alSource:Null<ALSource>;

	@:noCompletion
	private var alBufferPool:Null<Array<ALBuffer>>;

	@:noCompletion
	private var alQueuedBuffers:Null<Array<ALBuffer>>;

	@:noCompletion
	private var alSamples:Null<BytesData>;

	@:noCompletion
	private var alSamplesBytes:Null<Bytes>;

	@:noCompletion
	private var alSamplesView:Null<UInt8Array>;

	@:noCompletion
	private var alSampleRate:UInt32 = 0;

	@:noCompletion
	private var alFormat:Int = 0;

	@:noCompletion
	private var alFrameSize:UInt32 = 0;

	@:noCompletion
	private var _pendingVolume:Single = 1.0;
	#end

	/**
	 * Initializes an Audio object.
	 */
	public function new():Void
	{
		super();

		while (Handle.loading)
			Sys.sleep(0.01);

		if (Handle.instance == null)
			Handle.init();

		if (Application.current != null)
		{
			Application.current.onExit.add(onExit);
			Application.current.onUpdate.add(onAppUpdate);
			_appUpdateAttached = true;
		}
	}

	@:noCompletion
	private function retainNativeCallbackPin():RawPointer<cpp.Void>
	{
		if (_novaNativeCallbackPinned)
			return _novaNativeCallbackContext;

		#if hxcpp_zgc
		_novaNativeCallbackContext = untyped __cpp__('::hx::gc::Runtime::instance().retainNativeCallback(this)');
		if (_novaNativeCallbackContext == null)
			untyped __cpp__('throw std::bad_alloc()');
		#else
		_novaNativeCallbackContext = untyped __cpp__('this');
		#end

		_novaNativeCallbackPinned = true;
		return _novaNativeCallbackContext;
	}

	@:noCompletion
	private function releaseNativeCallbackPin():Void
	{
		if (!_novaNativeCallbackPinned)
			return;

		final callbackContext:RawPointer<cpp.Void> = _novaNativeCallbackContext;
		_novaNativeCallbackPinned = false;
		_novaNativeCallbackContext = untyped NULL;
		#if hxcpp_zgc
		untyped __cpp__('::hx::gc::Runtime::instance().releaseNativeCallback({0})', callbackContext);
		#end
	}

	@:noCompletion
	private function ensureNativeBridge():RawPointer<cpp.Void>
	{
		final ownerPtr:RawPointer<cpp.Void> = retainNativeCallbackPin();
		if (_nativeBridgeHandle == null)
			_nativeBridgeHandle = untyped __cpp__('::hxvlc_audio_bridge_create({0})', ownerPtr);
		return untyped __cpp__('::hxvlc_audio_bridge_raw({0})', _nativeBridgeHandle);
	}

	/**
	 * Loads media from the specified location.
	 * 
	 * @param location The location of the media file or stream.
	 * @param options Additional options to configure the media.
	 * @return `true` if the media was loaded successfully, `false` otherwise.
	 */
	public function load(location:hxvlc.util.Location, ?options:Array<String>):Bool
	{
		lifecycleMutex.acquire();
		if (_disposed)
		{
			lifecycleMutex.release();
			return false;
		}

		var result:Bool;
		try
		{
			result = loadUnlocked(location, options);
		}
		catch (e:Dynamic)
		{
			lifecycleMutex.release();
			throw e;
		}

		lifecycleMutex.release();
		return result;
	}

	@:noCompletion
	private function loadUnlocked(location:hxvlc.util.Location, ?options:Array<String>):Bool
	{
		if (Handle.instance == null)
			return false;

		var mediaItem:Pointer<LibVLC_Media_T>;

		if (location != null)
		{
			if ((location is String))
			{
				final location:String = cast(location, String);

				if (URL_VERIFICATION_REGEX.match(location))
					mediaItem = Pointer.fromRaw(LibVLC.media_new_location(Handle.instance.raw, location));
				else
					mediaItem = Pointer.fromRaw(LibVLC.media_new_path(Handle.instance.raw, Util.normalizePath(location)));
			}
			else if ((location is Int))
			{
				mediaItem = Pointer.fromRaw(LibVLC.media_new_fd(Handle.instance.raw, cast(location, Int)));
			}
			else if ((location is Bytes))
			{
				final bridgeRaw:RawPointer<cpp.Void> = ensureNativeBridge();
				mediaMutex.acquire();

				mediaInput = new BytesInput(cast(location, Bytes));

				mediaItem = Pointer.fromRaw(LibVLC.media_new_callbacks(Handle.instance.raw, untyped __cpp__('media_open'), untyped __cpp__('media_read'),
					untyped __cpp__('media_seek'), untyped NULL, bridgeRaw));

				mediaMutex.release();
			}
			else
				return false;
		}
		else
			return false;

		if (mediaPlayer == null)
		{
			mediaPlayer = Pointer.fromRaw(LibVLC.media_player_new(Handle.instance.raw));

			if (mediaPlayer != null)
			{
				final bridgeRaw:RawPointer<cpp.Void> = ensureNativeBridge();
				setupAudio(bridgeRaw);
				setupEvents(bridgeRaw);
			}
			else
				trace('Unable to initialize the LibVLC media player.');
		}

		if (mediaItem != null)
		{
			setMediaToPlayer(mediaItem, options);

			return true;
		}
		else
			trace('Unable to initialize the LibVLC media item.');

		return false;
	}

	/**
	 * Loads media from the specified location asynchronously.
	 * 
	 * @param location The location of the media file or stream.
	 * @param options Additional options to configure the media.
	 * @param onComplete A callback that is called after the media is loaded.
	 * @param onError A callback that is called if an error occurs.
	 */
	public function loadAsync(location:hxvlc.util.Location, ?options:Array<String>, ?onComplete:Void->Void, ?onError:String->Void):Void
	{
		Thread.create(function():Void
		{
			try
			{
				if (load(location, options))
				{
					MainLoop.runInMainThread(function():Void
					{
						if (!_disposed && onComplete != null)
							onComplete();
					});
				}
				else
				{
					MainLoop.runInMainThread(function():Void
					{
						if (!_disposed && onError != null)
							onError('Failed to load media.');
					});
				}
			}
			catch (e:Dynamic)
			{
				MainLoop.runInMainThread(function():Void
				{
					if (!_disposed && onError != null)
						onError(Std.string(e));
				});
			}
		});
	}

	public function releaseMedia():Void
	{
		lifecycleMutex.acquire();
		if (_disposed)
		{
			lifecycleMutex.release();
			return;
		}

		_closing = true;

		#if lime_openal
		syncStartTime = -1;
		_syncStartPts = -1;
		_startRequestedAt = -1;
		#end

		// Atomically sever VLC -> Audio_obj callbacks before releasing OpenAL / GC resources.
		if (_nativeBridgeHandle != null)
			untyped __cpp__('::hxvlc_audio_bridge_begin_close({0})', _nativeBridgeHandle);

		mediaMutex.acquire();
		mediaInput = null;
		mediaMutex.release();

		cleanupOpenAL();

		releaseNativeCallbackPin();

		final mpToRelease:Null<Pointer<LibVLC_Media_Player_T>> = mediaPlayer;
		mediaPlayer = null;
		final bridgeToRelease:RawPointer<cpp.Void> = _nativeBridgeHandle;
		_nativeBridgeHandle = untyped NULL;

		if (mpToRelease != null)
			untyped __cpp__('::hxvlc_audio_bridge_teardown_async({0}, {1})', mpToRelease.raw, bridgeToRelease);
		else if (bridgeToRelease != null)
			untyped __cpp__('::hxvlc_audio_bridge_teardown_async(nullptr, {0})', bridgeToRelease);

		if (!_disposed)
			_closing = false;

		lifecycleMutex.release();
	}

	/**
	 * Loads a media subitem from the current media's subitems list at the specified index.
	 * 
	 * @param index The index of the subitem to load.
	 * @param options Additional options to configure the loaded subitem.
	 * @return `true` if the subitem was loaded successfully, `false` otherwise.
	 */
	public function loadFromSubItem(index:Int, ?options:Array<String>):Bool
	{
		if (mediaPlayer != null)
		{
			final currentMediaItem:Pointer<LibVLC_Media_T> = Pointer.fromRaw(LibVLC.media_player_get_media(mediaPlayer.raw));

			if (currentMediaItem != null)
			{
				final currentMediaSubItems:Pointer<LibVLC_Media_List_T> = Pointer.fromRaw(LibVLC.media_subitems(currentMediaItem.raw));

				if (currentMediaSubItems != null)
				{
					final count:Int = LibVLC.media_list_count(currentMediaSubItems.raw);

					if (index >= 0 && index < count)
					{
						final mediaSubItem:Pointer<LibVLC_Media_T> = Pointer.fromRaw(LibVLC.media_list_item_at_index(currentMediaSubItems.raw, index));

						if (mediaSubItem != null)
						{
							setMediaToPlayer(mediaSubItem, options);

							LibVLC.media_list_release(currentMediaSubItems.raw);

							return true;
						}
					}

					LibVLC.media_list_release(currentMediaSubItems.raw);
				}

				LibVLC.media_release(currentMediaItem.raw);
			}
		}

		return false;
	}

	/**
	 * Parses the current media item with the specified options.
	 * 
	 * @param parse_flag The parsing option.
	 * @param timeout The timeout in milliseconds.
	 * @return `true` if parsing succeeded, `false` otherwise.
	 */
	public function parseWithOptions(parse_flag:Int, timeout:Int):Bool
	{
		if (mediaPlayer != null)
		{
			final currentMediaItem:Pointer<LibVLC_Media_T> = Pointer.fromRaw(LibVLC.media_player_get_media(mediaPlayer.raw));

			if (currentMediaItem != null)
			{
				final eventManager:Pointer<LibVLC_Event_Manager_T> = Pointer.fromRaw(LibVLC.media_event_manager(currentMediaItem.raw));

				if (eventManager != null)
				{
					final bridgeRaw:RawPointer<cpp.Void> = ensureNativeBridge();
					addEvent(eventManager, LibVLC_MediaParsedChanged, bridgeRaw);
					addEvent(eventManager, LibVLC_MediaMetaChanged, bridgeRaw);
				}
				else
					trace('Unable to initialize the LibVLC media event manager.');

				final result:Bool = LibVLC.media_parse_with_options(currentMediaItem.raw, parse_flag, timeout) == 0;

				LibVLC.media_release(currentMediaItem.raw);

				return result;
			}
		}

		return false;
	}

	/** Stops parsing the current media item. */
	public function parseStop():Void
	{
		if (mediaPlayer != null)
		{
			final currentMediaItem:Pointer<LibVLC_Media_T> = Pointer.fromRaw(LibVLC.media_player_get_media(mediaPlayer.raw));

			if (currentMediaItem != null)
			{
				LibVLC.media_parse_stop(currentMediaItem.raw);
				LibVLC.media_release(currentMediaItem.raw);
			}
		}
	}

	/**
	 * Adds a slave to the current media player.
	 * 
	 * @param type The slave type.
	 * @param uri URI of the slave (should contain a valid scheme).
	 * @param select `true` if this slave should be selected when it's loaded.
	 * @return `true` on success, `false` otherwise.
	 */
	public function addSlave(type:Int, url:String, select:Bool):Bool
	{
		return mediaPlayer != null && LibVLC.media_player_add_slave(mediaPlayer.raw, type, url, select) == 0;
	}

	/**
	 * Gets the description of available audio tracks of the current media player.
	 * 
	 * @return The list containing descriptions of available audio tracks.
	 */
	public function getAudioDescription():Array<TrackDescription>
	{
		final description:Array<TrackDescription> = [];

		if (mediaPlayer != null)
		{
			final rawDescription:Pointer<LibVLC_Track_Description_T> = Pointer.fromRaw(LibVLC.audio_get_track_description(mediaPlayer.raw));

			if (rawDescription != null)
				getDescription(rawDescription, description);
		}

		return description;
	}

	/**
	 * Starts playback.
	 * 
	 * @return `true` if playback started successfully, `false` otherwise.
	 */
	public function play():Bool
	{
		if (_nativeBridgeHandle != null && !_closing)
			untyped __cpp__('::hxvlc_audio_bridge_set_stopping({0}, false)', _nativeBridgeHandle);

		return mediaPlayer != null && LibVLC.media_player_play(mediaPlayer.raw) == 0;
	}

	/** Stops playback. */
	public function stop():Void
	{
		if (_nativeBridgeHandle != null)
			untyped __cpp__('::hxvlc_audio_bridge_set_stopping({0}, true)', _nativeBridgeHandle);

		#if lime_openal
		_syncStartPts = -1;
		_startRequestedAt = -1;

		if (alSource != null)
		{
			alMutex.acquire();

			try
			{
				if (alSource != null)
				{
					if (AL.getSourcei(alSource, AL.SOURCE_STATE) != AL.STOPPED)
						AL.sourceStop(alSource);

					if (alBufferPool != null)
					{
						final queued:Int = AL.getSourcei(alSource, AL.BUFFERS_QUEUED);
						if (queued > 0)
						{
							for (alBuffer in AL.sourceUnqueueBuffers(alSource, queued))
								alBufferPool.push(alBuffer);
						}
					}

					if (alQueuedBuffers != null)
						alQueuedBuffers.resize(0);
				}
			}
			catch (e:Dynamic) {}

			alMutex.release();
		}
		#end

		if (mediaPlayer != null)
			untyped __cpp__('::hxvlc_audio_bridge_stop_mp({0})', mediaPlayer.raw);

		if (_nativeBridgeHandle != null && !_closing)
			untyped __cpp__('::hxvlc_audio_bridge_set_stopping({0}, false)', _nativeBridgeHandle);
	}

	/** Pauses playback. */
	public function pause():Void
	{
		if (mediaPlayer != null)
			LibVLC.media_player_set_pause(mediaPlayer.raw, 1);
	}

	/** Resumes playback. */
	public function resume():Void
	{
		if (mediaPlayer != null)
			LibVLC.media_player_set_pause(mediaPlayer.raw, 0);
	}

	/** Toggles the pause state. */
	public function togglePaused():Void
	{
		if (mediaPlayer != null)
			LibVLC.media_player_pause(mediaPlayer.raw);
	}

	/** Moves to the previous chapter, if supported. */
	public function previousChapter():Void
	{
		if (mediaPlayer != null)
			LibVLC.media_player_previous_chapter(mediaPlayer.raw);
	}

	/** Moves to the next chapter, if supported. */
	public function nextChapter():Void
	{
		if (mediaPlayer != null)
			LibVLC.media_player_next_chapter(mediaPlayer.raw);
	}

	/**
	 * Retrieves metadata for the current media item.
	 * 
	 * @param e_meta The metadata type.
	 * @return The metadata value as a string, or `null` if not available.
	 */
	public function getMeta(e_meta:Int):Null<String>
	{
		if (mediaPlayer != null)
		{
			final currentMediaItem:Pointer<LibVLC_Media_T> = Pointer.fromRaw(LibVLC.media_player_get_media(mediaPlayer.raw));

			if (currentMediaItem != null)
			{
				final rawMeta:CastCharStar = LibVLC.media_get_meta(currentMediaItem.raw, e_meta);

				if (rawMeta != null)
				{
					final meta:String = new String(untyped rawMeta);

					LibVLC.media_release(currentMediaItem.raw);

					return meta;
				}
				else
					LibVLC.media_release(currentMediaItem.raw);
			}
		}

		return null;
	}

	/**
	 * Sets metadata for the current media item.
	 * 
	 * @param e_meta The metadata type.
	 * @param value The metadata value.
	 */
	public function setMeta(e_meta:Int, value:String):Void
	{
		if (mediaPlayer != null && value != null)
		{
			final currentMediaItem:Pointer<LibVLC_Media_T> = Pointer.fromRaw(LibVLC.media_player_get_media(mediaPlayer.raw));

			if (currentMediaItem != null)
			{
				LibVLC.media_set_meta(currentMediaItem.raw, e_meta, value);
				LibVLC.media_release(currentMediaItem.raw);
			}
		}
	}

	/**
	 * Saves the metadata of the current media item.
	 * 
	 * @return `true` if the metadata was saved successfully, `false` otherwise.
	 */
	public function saveMeta():Bool
	{
		if (mediaPlayer != null)
		{
			final currentMediaItem:Pointer<LibVLC_Media_T> = Pointer.fromRaw(LibVLC.media_player_get_media(mediaPlayer.raw));

			if (currentMediaItem != null)
			{
				final result:Bool = LibVLC.media_save_meta(currentMediaItem.raw) != 0;

				LibVLC.media_release(currentMediaItem.raw);

				return result;
			}
		}

		return false;
	}

	@:noCompletion
	private function cleanupOpenAL():Void
	{
		#if lime_openal
		alMutex.acquire();

		try
		{
			if (alSource != null)
			{
				if (AL.getSourcei(alSource, AL.SOURCE_STATE) != AL.STOPPED)
					AL.sourceStop(alSource);

				final queued:Int = AL.getSourcei(alSource, AL.BUFFERS_QUEUED);
				if (queued > 0)
				{
					for (alBuffer in AL.sourceUnqueueBuffers(alSource, queued))
						AL.deleteBuffer(alBuffer);
				}

				AL.deleteSource(alSource);
				alSource = null;
			}

			if (alBufferPool != null)
			{
				AL.deleteBuffers(alBufferPool);
				alBufferPool = null;
			}

			alQueuedBuffers = null;

			if (alSamples != null)
				alSamples.setUnmanagedData(Pointer.fromRaw(untyped __cpp__('(unsigned char *)0')), 0);
			alSamples = null;
			alSamplesBytes = null;
			alSamplesView = null;
		}
		catch (e:Dynamic) {}

		alMutex.release();
		#end
	}

	/** Frees the memory that is used to store the Audio object. */
	public function dispose():Void
	{
		lifecycleMutex.acquire();
		if (_disposed)
		{
			lifecycleMutex.release();
			return;
		}

		_disposed = true;
		_closing = true;

		if (Application.current != null)
		{
			Application.current.onExit.remove(onExit);
			if (_appUpdateAttached)
			{
				Application.current.onUpdate.remove(onAppUpdate);
				_appUpdateAttached = false;
			}
		}

		#if lime_openal
		syncStartTime = -1;
		_syncStartPts = -1;
		_startRequestedAt = -1;
		#end

		// Atomically sever VLC -> Audio_obj callbacks before releasing OpenAL / GC resources.
		// Waits only for any in-flight microsecond audio/media callback (in GC-free zone),
		// never for libvlc_media_player_stop/release.
		if (_nativeBridgeHandle != null)
			untyped __cpp__('::hxvlc_audio_bridge_begin_close({0})', _nativeBridgeHandle);

		mediaMutex.acquire();
		mediaInput = null;
		mediaMutex.release();

		cleanupOpenAL();

		releaseNativeCallbackPin();

		final mpToRelease:Null<Pointer<LibVLC_Media_Player_T>> = mediaPlayer;
		mediaPlayer = null;
		final bridgeToRelease:RawPointer<cpp.Void> = _nativeBridgeHandle;
		_nativeBridgeHandle = untyped NULL;

		if (mpToRelease != null)
			untyped __cpp__('::hxvlc_audio_bridge_teardown_async({0}, {1})', mpToRelease.raw, bridgeToRelease);
		else if (bridgeToRelease != null)
			untyped __cpp__('::hxvlc_audio_bridge_teardown_async(nullptr, {0})', bridgeToRelease);

		lifecycleMutex.release();
	}

	@:noCompletion
	private function onExit(code:Int):Void
	{
		dispose();
	}

	@:noCompletion
	private function onAppUpdate(deltaTime:Float):Void
	{
		pollNativeEvents();
	}

	@:noCompletion
	private function pollNativeEvents():Void
	{
		if (!isValid() || _nativeBridgeHandle == null)
			return;

		final bridgeRaw:RawPointer<cpp.Void> = untyped __cpp__('::hxvlc_audio_bridge_raw({0})', _nativeBridgeHandle);
		if (bridgeRaw == null)
			return;

		final mask:UInt32 = untyped __cpp__('static_cast<::HxvlcAudioNativeBridge *>({0})->eventMask.exchange(0, std::memory_order_acq_rel)', bridgeRaw);
		if (mask == 0)
			return;

		if ((mask & (1 << 0)) != 0 && isValid() && onOpening != null)
			onOpening.dispatch();

		if ((mask & (1 << 6)) != 0 && isValid() && onMediaChanged != null)
			onMediaChanged.dispatch();

		if ((mask & (1 << 15)) != 0 && isValid())
			dispatchPendingESEvents(bridgeRaw);

		if ((mask & (1 << 11)) != 0 && isValid() && onLengthChanged != null)
		{
			final newLength:Int64 = untyped __cpp__('static_cast<::HxvlcAudioNativeBridge *>({0})->lastLength.load(std::memory_order_relaxed)', bridgeRaw);
			onLengthChanged.dispatch(newLength);
		}

		if ((mask & (1 << 1)) != 0 && isValid() && onPlaying != null)
			onPlaying.dispatch();

		if ((mask & (1 << 7)) != 0 && isValid() && onCorked != null)
			onCorked.dispatch();

		if ((mask & (1 << 8)) != 0 && isValid() && onUncorked != null)
			onUncorked.dispatch();

		if ((mask & (1 << 9)) != 0 && isValid() && onTimeChanged != null)
		{
			final newTime:Int64 = untyped __cpp__('static_cast<::HxvlcAudioNativeBridge *>({0})->lastTime.load(std::memory_order_relaxed)', bridgeRaw);
			onTimeChanged.dispatch(newTime);
		}

		if ((mask & (1 << 10)) != 0 && isValid() && onPositionChanged != null)
		{
			final newPos:Single = untyped __cpp__('static_cast<::HxvlcAudioNativeBridge *>({0})->lastPosition.load(std::memory_order_relaxed)', bridgeRaw);
			onPositionChanged.dispatch(newPos);
		}

		if ((mask & (1 << 12)) != 0 && isValid() && onChapterChanged != null)
		{
			final newChapter:Int = untyped __cpp__('static_cast<::HxvlcAudioNativeBridge *>({0})->lastChapter.load(std::memory_order_relaxed)', bridgeRaw);
			onChapterChanged.dispatch(newChapter);
		}

		if ((mask & (1 << 13)) != 0 && isValid() && onMediaParsedChanged != null)
		{
			final newStatus:Int = untyped __cpp__('static_cast<::HxvlcAudioNativeBridge *>({0})->lastParsedStatus.load(std::memory_order_relaxed)', bridgeRaw);
			onMediaParsedChanged.dispatch(newStatus);
		}

		if ((mask & (1 << 14)) != 0 && isValid() && onMediaMetaChanged != null)
			onMediaMetaChanged.dispatch();

		if ((mask & (1 << 3)) != 0 && isValid() && onPaused != null)
			onPaused.dispatch();

		if ((mask & (1 << 2)) != 0 && isValid() && onStopped != null)
			onStopped.dispatch();

		if ((mask & (1 << 4)) != 0 && isValid() && onEndReached != null)
			onEndReached.dispatch();

		if ((mask & (1 << 5)) != 0 && isValid() && onEncounteredError != null)
		{
			var errStr:String = 'Unknown error';
			untyped __cpp__('
				{
					::HxvlcAudioNativeBridge *b = static_cast<::HxvlcAudioNativeBridge *>({0});
					std::lock_guard<std::mutex> lk(b->eventMutex);
					if (!b->lastError.empty())
						{1} = ::String(b->lastError.c_str());
				}
			', bridgeRaw, errStr);
			onEncounteredError.dispatch(errStr);
		}
	}

	@:noCompletion
	private function dispatchPendingESEvents(bridgeRaw:RawPointer<cpp.Void>):Void
	{
		untyped __cpp__('
			{
				::HxvlcAudioNativeBridge *b = static_cast<::HxvlcAudioNativeBridge *>({0});
				std::vector<::HxvlcAudioEsEvent> localEvents;
				{
					std::lock_guard<std::mutex> lk(b->eventMutex);
					localEvents.swap(b->esEvents);
				}
				for (const auto &ev : localEvents)
				{
					if (!this->isValid())
						break;
					this->dispatchSingleESEvent(ev.kind, ev.type, ev.id);
				}
			}
		', bridgeRaw);
	}

	@:keep
	@:noCompletion
	@:noDebug
	@:unreflective
	private function dispatchSingleESEvent(kind:Int, esType:Int, esId:Int):Void
	{
		switch (kind)
		{
			case 0:
				if (onESAdded != null)
					onESAdded.dispatch(esType, esId);
			case 1:
				if (onESDeleted != null)
					onESDeleted.dispatch(esType, esId);
			case 2:
				if (onESSelected != null)
					onESSelected.dispatch(esType, esId);
			default:
		}
	}

	@:noCompletion
	private function get_mrl():Null<String>
	{
		if (mediaPlayer != null)
		{
			final currentMediaItem:Pointer<LibVLC_Media_T> = Pointer.fromRaw(LibVLC.media_player_get_media(mediaPlayer.raw));

			if (currentMediaItem != null)
			{
				final rawMrl:CastCharStar = LibVLC.media_get_mrl(currentMediaItem.raw);

				if (rawMrl != null)
				{
					final mrl:String = new String(untyped rawMrl);

					LibVLC.media_release(currentMediaItem.raw);

					return mrl;
				}
				else
					LibVLC.media_release(currentMediaItem.raw);
			}
		}

		return null;
	}

	@:noCompletion
	private function get_stats():Null<Stats>
	{
		if (mediaPlayer != null)
		{
			final currentMediaItem:Pointer<LibVLC_Media_T> = Pointer.fromRaw(LibVLC.media_player_get_media(mediaPlayer.raw));

			if (currentMediaItem != null)
			{
				final currentMediaStats:LibVLC_Media_Stats_T = new LibVLC_Media_Stats_T();

				if (LibVLC.media_get_stats(currentMediaItem.raw, Pointer.addressOf(currentMediaStats).raw) != 0)
				{
					final stats:Stats = Stats.fromMediaStats(currentMediaStats);

					LibVLC.media_release(currentMediaItem.raw);

					return stats;
				}
				else
					LibVLC.media_release(currentMediaItem.raw);
			}
		}

		return null;
	}

	@:noCompletion
	private function get_duration():Int64
	{
		if (mediaPlayer != null)
		{
			final currentMediaItem:Pointer<LibVLC_Media_T> = Pointer.fromRaw(LibVLC.media_player_get_media(mediaPlayer.raw));

			if (currentMediaItem != null)
			{
				final duration:Int64 = LibVLC.media_get_duration(currentMediaItem.raw);

				LibVLC.media_release(currentMediaItem.raw);

				return duration;
			}
		}

		return -1;
	}

	@:noCompletion
	private function get_isPlaying():Bool
	{
		return mediaPlayer != null && LibVLC.media_player_is_playing(mediaPlayer.raw) != 0;
	}

	@:noCompletion
	private function get_length():Int64
	{
		return mediaPlayer != null ? LibVLC.media_player_get_length(mediaPlayer.raw) : -1;
	}

	@:noCompletion
	private function get_time():Int64
	{
		if (mediaPlayer != null)
		{
			var time:Int64 = LibVLC.media_player_get_time(mediaPlayer.raw);

			if (time != -1)
			{
				var currentTimestamp:Float = System.getTimer();

				if (time != _cachedTime)
				{
					_cachedTime = time;
					_cachedTimestamp = currentTimestamp;
				}
				else if (isPlaying)
				{
					var elapsed:Float = currentTimestamp - _cachedTimestamp;

					if (elapsed > 0)
					{
						time += Math.round(elapsed * rate);
					}
				}
			}

			return time;
		}

		return -1;
	}

	@:noCompletion
	private function set_time(value:Int64):Int64
	{
		if (mediaPlayer != null)
		{
			LibVLC.media_player_set_time(mediaPlayer.raw, value);

			_cachedTime = value;
			_cachedTimestamp = System.getTimer();
		}

		return value;
	}

	@:noCompletion
	private function get_position():Single
	{
		return mediaPlayer != null ? LibVLC.media_player_get_position(mediaPlayer.raw) : -1.0;
	}

	@:noCompletion
	private function set_position(value:Single):Single
	{
		if (mediaPlayer != null)
			LibVLC.media_player_set_position(mediaPlayer.raw, value);

		return value;
	}

	@:noCompletion
	private function get_chapter():Int
	{
		return mediaPlayer != null ? LibVLC.media_player_get_chapter(mediaPlayer.raw) : -1;
	}

	@:noCompletion
	private function set_chapter(value:Int):Int
	{
		if (mediaPlayer != null)
			LibVLC.media_player_set_chapter(mediaPlayer.raw, value);

		return value;
	}

	@:noCompletion
	private function get_chapterCount():Int
	{
		return mediaPlayer != null ? LibVLC.media_player_get_chapter_count(mediaPlayer.raw) : -1;
	}

	@:noCompletion
	private function get_rate():Single
	{
		return mediaPlayer != null ? LibVLC.media_player_get_rate(mediaPlayer.raw) : 1;
	}

	@:noCompletion
	private function set_rate(value:Single):Single
	{
		if (mediaPlayer != null)
			LibVLC.media_player_set_rate(mediaPlayer.raw, value);

		return value;
	}

	@:noCompletion
	private function get_isSeekable():Bool
	{
		return mediaPlayer != null && LibVLC.media_player_is_seekable(mediaPlayer.raw) != 0;
	}

	@:noCompletion
	private function get_canPause():Bool
	{
		return mediaPlayer != null && LibVLC.media_player_can_pause(mediaPlayer.raw) != 0;
	}

	@:noCompletion
	private function get_volume():Single
	{
		#if lime_openal
		alMutex.acquire();
		final v:Single = alSource != null ? AL.getSourcef(alSource, AL.GAIN) : _pendingVolume;
		alMutex.release();
		return v;
		#else
		return -1;
		#end
	}

	@:noCompletion
	private function set_volume(value:Single):Single
	{
		#if lime_openal
		final clamped:Single = cast Math.abs(value);
		alMutex.acquire();
		_pendingVolume = clamped;
		if (alSource != null)
			AL.sourcef(alSource, AL.GAIN, clamped);
		alMutex.release();
		#end

		return value;
	}

	@:noCompletion
	private function get_role():UInt
	{
		return mediaPlayer != null ? LibVLC.media_player_get_role(mediaPlayer.raw) : 0;
	}

	@:noCompletion
	private function set_role(value:UInt):UInt
	{
		if (mediaPlayer != null)
			LibVLC.media_player_set_role(mediaPlayer.raw, value);

		return value;
	}

	@:noCompletion
	private function get_audioTrackCount():Int
	{
		return mediaPlayer != null ? LibVLC.audio_get_track_count(mediaPlayer.raw) : -1;
	}

	@:noCompletion
	private function get_audioTrack():Int
	{
		return mediaPlayer != null ? LibVLC.audio_get_track(mediaPlayer.raw) : -1;
	}

	@:noCompletion
	private function set_audioTrack(value:Int):Int
	{
		if (mediaPlayer != null)
			LibVLC.audio_set_track(mediaPlayer.raw, value);

		return value;
	}

	@:noCompletion
	private function get_audioDelay():Int64
	{
		return mediaPlayer != null ? LibVLC.audio_get_delay(mediaPlayer.raw) : 0;
	}

	@:noCompletion
	private function set_audioDelay(value:Int64):Int64
	{
		if (mediaPlayer != null)
			LibVLC.audio_set_delay(mediaPlayer.raw, value);

		return value;
	}

	@:keep
	@:noCompletion
	@:noDebug
	@:unreflective
	private function mediaOpen(sizep:RawPointer<UInt64>):Int
	{
		mediaMutex.acquire();

		if (mediaInput != null)
		{
			sizep[0] = cast mediaInput.length;

			mediaMutex.release();

			return 0;
		}

		mediaMutex.release();

		return -1;
	}

	@:keep
	@:noCompletion
	@:noDebug
	@:unreflective
	private function mediaRead(buf:RawPointer<UInt8>, len:SizeT):SSizeT
	{
		mediaMutex.acquire();

		final bytesRead:Int = mediaInput != null ? Util.readFromInput(mediaInput, Pointer.fromRaw(buf), cast len) : -1;

		mediaMutex.release();

		return bytesRead;
	}

	@:keep
	@:noCompletion
	@:noDebug
	@:unreflective
	private function mediaSeek(offset:UInt64):Int
	{
		mediaMutex.acquire();

		if (mediaInput != null)
		{
			mediaInput.position = cast offset;

			final result:Int = mediaInput.position > mediaInput.length ? -1 : 0;

			mediaMutex.release();

			return result;
		}

		mediaMutex.release();

		return -1;
	}

	@:noCompletion
	private inline function isStoppingOrClosing():Bool
	{
		return _closing || _nativeBridgeHandle == null || untyped __cpp__('::hxvlc_audio_bridge_is_stopping({0})', _nativeBridgeHandle);
	}

	@:keep
	@:noCompletion
	@:noDebug
	@:unreflective
	private function audioPlay(samples:RawPointer<UInt8>, count:UInt32, pts:Int64):Void
	{
		#if lime_openal
		if (isStoppingOrClosing())
			return;

		if (alSource != null && alBufferPool != null)
		{
			if (syncStartTime != -1)
			{
				if (_syncStartPts == -1)
					_syncStartPts = pts;

				final targetTime:Float = syncStartTime + (cast(pts - _syncStartPts, Float) / 1000.0);
				final currentTime:Float = System.getTimer();

				if (!isStoppingOrClosing() && targetTime > currentTime + 2)
				{
					var sleepMs:Float = targetTime - currentTime;
					if (sleepMs > 100)
						sleepMs = 100;
					while (!isStoppingOrClosing() && sleepMs > 0)
					{
						var stepMs:Float = sleepMs;
						if (stepMs > 5)
							stepMs = 5;
						Sys.sleep(stepMs / 1000.0);
						sleepMs -= stepMs;
					}
				}
			}

			if (isStoppingOrClosing())
				return;

			alMutex.acquire();
			if (isStoppingOrClosing() || alSource == null || alBufferPool == null || alQueuedBuffers == null)
			{
				alMutex.release();
				return;
			}

			final processed:Int = AL.getSourcei(alSource, AL.BUFFERS_PROCESSED);
			if (processed > 0)
			{
				for (alBuffer in AL.sourceUnqueueBuffers(alSource, processed))
					alBufferPool.push(alBuffer);

				alQueuedBuffers.splice(0, processed);
			}

			var alBuffer:Null<ALBuffer> = alBufferPool.shift();
			if (alBuffer == null)
				alBuffer = AL.createBuffer();

			if (alBuffer == null)
			{
				alMutex.release();
				return;
			}

			if (alSamples == null)
				alSamples = new BytesData();

			final byteLen:Int = cast(count * alFrameSize);
			alSamples.setUnmanagedData(cast samples, byteLen);

			var samplesBytes:Null<Bytes> = alSamplesBytes;
			var samplesView:Null<UInt8Array> = alSamplesView;
			if (samplesBytes == null || samplesView == null)
			{
				samplesBytes = Bytes.ofData(alSamples);
				samplesView = UInt8Array.fromBytes(samplesBytes);
				alSamplesBytes = samplesBytes;
				alSamplesView = samplesView;
			}
			else
			{
				samplesBytes.length = byteLen;
				final viewBase:lime.utils.ArrayBufferView = samplesView;
				viewBase.byteLength = byteLen;
				viewBase.length = byteLen;
			}

			try
			{
				AL.bufferData(alBuffer, alFormat, samplesView, byteLen, alSampleRate);
				AL.sourceQueueBuffer(alSource, alBuffer);
				alQueuedBuffers.push(alBuffer);

				if (!isStoppingOrClosing() && AL.getSourcei(alSource, AL.SOURCE_STATE) != AL.PLAYING)
				{
					final currentTime:Float = System.getTimer();
					if (_startRequestedAt == -1)
						_startRequestedAt = currentTime;

					final queuedBuffers:Int = AL.getSourcei(alSource, AL.BUFFERS_QUEUED);
					final allowStartByTimeout:Bool = _startRequestedAt != -1 && (currentTime - _startRequestedAt) >= MAX_START_WAIT_MS;
					final allowStartByBuffer:Bool = queuedBuffers >= MIN_START_QUEUED_BUFFERS;
					final hasSync:Bool = syncStartTime != -1;
					final timeReached:Bool = !hasSync || currentTime + 1 >= syncStartTime;

					final shouldStart:Bool = queuedBuffers > 0 && timeReached && (hasSync || allowStartByBuffer || allowStartByTimeout);

					if (shouldStart)
					{
						AL.sourcePlay(alSource);
						_startRequestedAt = -1;
					}
				}
				else if (!isStoppingOrClosing())
				{
					_startRequestedAt = -1;
				}
			}
			catch (e:Dynamic) {}

			alSamples.setUnmanagedData(Pointer.fromRaw(untyped __cpp__('(unsigned char *)0')), 0);

			alMutex.release();
		}
		#end
	}

	@:keep
	@:noCompletion
	@:noDebug
	@:unreflective
	private function audioResume(pts:Int64):Void
	{
		#if lime_openal
		if (alSource != null)
		{
			alMutex.acquire();

			if (alSource != null && AL.getSourcei(alSource, AL.SOURCE_STATE) == AL.PAUSED)
				AL.sourcePlay(alSource);

			alMutex.release();
		}
		#end
	}

	@:keep
	@:noCompletion
	@:noDebug
	@:unreflective
	private function audioPause(pts:Int64):Void
	{
		#if lime_openal
		if (alSource != null)
		{
			alMutex.acquire();

			if (alSource != null && AL.getSourcei(alSource, AL.SOURCE_STATE) != AL.PAUSED)
				AL.sourcePause(alSource);

			alMutex.release();
		}
		#end
	}

	@:keep
	@:noCompletion
	@:noDebug
	@:unreflective
	private function audioFlush(pts:Int64):Void
	{
		#if lime_openal
		if (alSource != null)
		{
			alMutex.acquire();

			try
			{
				if (alSource != null)
				{
					if (AL.getSourcei(alSource, AL.SOURCE_STATE) != AL.STOPPED)
						AL.sourceStop(alSource);

					if (alBufferPool != null)
					{
						final queued:Int = AL.getSourcei(alSource, AL.BUFFERS_QUEUED);
						if (queued > 0)
						{
							for (alBuffer in AL.sourceUnqueueBuffers(alSource, queued))
								alBufferPool.push(alBuffer);
						}
					}

					if (alQueuedBuffers != null)
						alQueuedBuffers.resize(0);
				}
			}
			catch (e:Dynamic) {}

			alMutex.release();
		}

		_syncStartPts = -1;
		_startRequestedAt = -1;
		#end
	}

	@:keep
	@:noCompletion
	@:noDebug
	@:unreflective
	private function audioSetup(format:CastCharStar, rate:RawPointer<UInt32>, channels:RawPointer<UInt32>):Int
	{
		#if lime_openal
		if (_closing)
			return 1;

		alMutex.acquire();
		if (_closing)
		{
			alMutex.release();
			return 1;
		}

		if (alSource == null)
		{
			alSource = AL.createSource();
			if (alSource != null)
				AL.sourcef(alSource, AL.GAIN, _pendingVolume);
		}

		if (alBufferPool == null)
			alBufferPool = AL.genBuffers(MAX_AUDIO_BUFFER_COUNT);

		if (alQueuedBuffers == null)
			alQueuedBuffers = [];

		alSampleRate = rate[0];

		if (alSamples == null)
			alSamples = new BytesData();

		if (alUseEXTFLOAT32 == null)
			alUseEXTFLOAT32 = AL.isExtensionPresent('AL_EXT_FLOAT32');

		if (alUseEXTMCFORMATS == null)
			alUseEXTMCFORMATS = AL.isExtensionPresent('AL_EXT_MCFORMATS');

		var alChannelsToUse:Int = channels[0];

		if (alUseEXTMCFORMATS == true && alChannelsToUse > 8)
			alChannelsToUse = 8;
		else if (alChannelsToUse > 2)
			alChannelsToUse = 2;

		{
			final useFloat32:Bool = alUseEXTFLOAT32 == true && (new String(untyped format) == 'FL32');

			Stdlib.nativeMemcpy(untyped format, untyped cpp.CastCharStar.fromString(useFloat32 ? 'FL32' : 'S16N'), 4);

			switch (alChannelsToUse)
			{
				case 1:
					alFormat = AL.getEnumValue(useFloat32 ? 'AL_FORMAT_MONO_FLOAT32' : 'AL_FORMAT_MONO16');
					alChannelsToUse = 1;
				case 2 | 3:
					alFormat = AL.getEnumValue(useFloat32 ? 'AL_FORMAT_STEREO_FLOAT32' : 'AL_FORMAT_STEREO16');
					alChannelsToUse = 2;
				case 4:
					alFormat = AL.getEnumValue(useFloat32 ? 'AL_FORMAT_QUAD32' : 'AL_FORMAT_QUAD16');
					alChannelsToUse = 4;
				case 5 | 6:
					alFormat = AL.getEnumValue(useFloat32 ? 'AL_FORMAT_51CHN32' : 'AL_FORMAT_51CHN16');
					alChannelsToUse = 6;
				case 7 | 8:
					alFormat = AL.getEnumValue(useFloat32 ? 'AL_FORMAT_71CHN32' : 'AL_FORMAT_71CHN16');
					alChannelsToUse = 8;
			}

			alFrameSize = (useFloat32 ? Stdlib.sizeof(Float32) : Stdlib.sizeof(Int16)) * alChannelsToUse;
		}

		channels[0] = alChannelsToUse;

		alMutex.release();

		return 0;
		#else
		return 1;
		#end
	}

	@:keep
	@:noCompletion
	@:noDebug
	@:unreflective
	private function audioSetVolume(volume:Single, mute:Bool):Void {}

	@:noCompletion
	@:noDebug
	@:unreflective
	private inline function isValid():Bool
	{
		return !_closing && !_disposed && mediaPlayer != null;
	}

	@:noCompletion
	@:noDebug
	@:unreflective
	private function getDescription(rawDescription:Pointer<LibVLC_Track_Description_T>, description:Array<TrackDescription>):Void
	{
		var nextDescription:Pointer<LibVLC_Track_Description_T> = rawDescription;

		while (nextDescription != null)
		{
			description.push(TrackDescription.fromTrackDescription(nextDescription[0]));

			nextDescription = Pointer.fromRaw(nextDescription[0].p_next);
		}

		LibVLC.track_description_list_release(rawDescription.raw);
	}

	@:noCompletion
	@:noDebug
	@:unreflective
	private function setMediaToPlayer(mediaItem:Pointer<LibVLC_Media_T>, ?options:Array<String>):Void
	{
		if (mediaPlayer == null)
			return;

		if (options != null)
		{
			for (option in options)
			{
				if (option != null && option.length > 0)
				{
					if (option.indexOf(':group-volume=') == 0)
					{
						final value:Float = Std.parseFloat(option.substring(14));

						if (!Math.isNaN(value))
							groupVolume = cast value;
					}

					LibVLC.media_add_option(mediaItem.raw, option);
				}
			}
		}

		untyped __cpp__('::hxvlc_audio_bridge_set_media({0}, {1})', mediaPlayer.raw, mediaItem.raw);

		LibVLC.media_release(mediaItem.raw);
	}

	@:noCompletion
	@:noDebug
	@:unreflective
	private function setupAudio(bridgeRaw:RawPointer<cpp.Void>):Void
	{
		if (mediaPlayer == null)
			return;

		LibVLC.audio_set_callbacks(mediaPlayer.raw, untyped __cpp__('audio_play'), untyped __cpp__('audio_pause'), untyped __cpp__('audio_resume'),
			untyped __cpp__('audio_flush'), untyped NULL, bridgeRaw);
		LibVLC.audio_set_volume_callback(mediaPlayer.raw, untyped __cpp__('audio_set_volume'));
		LibVLC.audio_set_format_callbacks(mediaPlayer.raw, untyped __cpp__('audio_setup'), untyped NULL);
	}

	@:noCompletion
	@:noDebug
	@:unreflective
	private function setupEvents(bridgeRaw:RawPointer<cpp.Void>):Void
	{
		if (mediaPlayer != null)
		{
			final eventManager:Pointer<LibVLC_Event_Manager_T> = Pointer.fromRaw(LibVLC.media_player_event_manager(mediaPlayer.raw));

			if (eventManager != null)
			{
				addEvent(eventManager, LibVLC_MediaPlayerOpening, bridgeRaw);
				addEvent(eventManager, LibVLC_MediaPlayerPlaying, bridgeRaw);
				addEvent(eventManager, LibVLC_MediaPlayerStopped, bridgeRaw);
				addEvent(eventManager, LibVLC_MediaPlayerPaused, bridgeRaw);
				addEvent(eventManager, LibVLC_MediaPlayerEndReached, bridgeRaw);
				addEvent(eventManager, LibVLC_MediaPlayerEncounteredError, bridgeRaw);
				addEvent(eventManager, LibVLC_MediaPlayerMediaChanged, bridgeRaw);
				addEvent(eventManager, LibVLC_MediaPlayerESAdded, bridgeRaw);
				addEvent(eventManager, LibVLC_MediaPlayerESDeleted, bridgeRaw);
				addEvent(eventManager, LibVLC_MediaPlayerESSelected, bridgeRaw);
				addEvent(eventManager, LibVLC_MediaPlayerCorked, bridgeRaw);
				addEvent(eventManager, LibVLC_MediaPlayerUncorked, bridgeRaw);
				addEvent(eventManager, LibVLC_MediaPlayerTimeChanged, bridgeRaw);
				addEvent(eventManager, LibVLC_MediaPlayerPositionChanged, bridgeRaw);
				addEvent(eventManager, LibVLC_MediaPlayerLengthChanged, bridgeRaw);
				addEvent(eventManager, LibVLC_MediaPlayerChapterChanged, bridgeRaw);
			}
			else
				trace('Unable to initialize the LibVLC media player event manager.');
		}
	}

	@:noCompletion
	@:noDebug
	@:unreflective
	private function addEvent(eventManager:Pointer<LibVLC_Event_Manager_T>, type:Int, bridgeRaw:RawPointer<cpp.Void>):Void
	{
		if (LibVLC.event_attach(eventManager.raw, type, untyped __cpp__('::hxvlc_audio_event_callback'), bridgeRaw) != 0)
			trace('Failed to attach event (${LibVLC.event_type_name(type)})');
	}
}
