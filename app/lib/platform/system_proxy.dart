// design.md §19.2 #23（FR-7.7）：读 Windows 的系统代理设置。「设置 → 网络和
// Internet → 代理」写的就是注册表
//
//   HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings
//     ProxyEnable     DWORD   1 = 用下面这个手动代理
//     ProxyServer     字符串  `主机:端口`，或者 `http=…;https=…`
//     ProxyOverride   字符串  例外名单（分号分开）
//     AutoConfigURL   字符串  自动配置脚本（PAC）的地址
//
// 这里只读不写：改系统设置不是音匣该做的事。原文怎么变成规则在
// core/net/proxy.dart（SystemProxy）。别的平台没有能这样读的「系统代理」（Android /
// iOS 不把系统代理开放给普通应用），一律当没开，ProxyRules 会退回环境变量。
//
// 走 dart:ffi 直接调 advapi32.dll 的 RegGetValueW：只读几个值，不值得为它开一条
// 原生通道。每次建连接都会读一遍（ProxyRules.findProxy），一次几微秒，不做缓存
// ——省得「刚在系统里打开代理，音匣还要等一会儿才认」。
import 'dart:ffi' as ffi;
import 'package:ffi/ffi.dart';

import '../core/net/proxy.dart';
import 'yx_platform.dart';

const _subKey = r'Software\Microsoft\Windows\CurrentVersion\Internet Settings';

// RegGetValueW 的标志：只认这种类型的值，别的类型按「没有」处理。
// （RRF_RT_REG_DWORD 是 0x10，不是 0x04——0x04 是 REG_EXPAND_SZ；写错的话
// ProxyEnable 永远读不到，系统代理开着也当没开。system_proxy_test 拿 `reg query`
// 的输出对过。）
const _rrfRegSz = 0x00000002;
const _rrfRegDword = 0x00000010;

// HKEY_CURRENT_USER。SDK 里的宏是 (HKEY)(ULONG_PTR)((LONG)0x80000001)：先按有符号
// 32 位取成负数、再扩到指针宽度，所以 64 位上是高 32 位全 1 的那个值——不能直接
// 写 0x80000001，系统会把它当成一个普通（无效的）句柄。
const _hkeyCurrentUser = -2147483647;

const _errorSuccess = 0;
// 缓冲区不够。带 NULL 缓冲区只问长度时，有的值返回它、有的直接返回成功。
const _errorMoreData = 234;

typedef _RegGetValueNative = ffi.Int32 Function(
  ffi.IntPtr,
  ffi.Pointer<Utf16>,
  ffi.Pointer<Utf16>,
  ffi.Uint32,
  ffi.Pointer<ffi.Uint32>,
  ffi.Pointer<ffi.NativeType>,
  ffi.Pointer<ffi.Uint32>,
);
typedef _RegGetValueDart = int Function(
  int,
  ffi.Pointer<Utf16>,
  ffi.Pointer<Utf16>,
  int,
  ffi.Pointer<ffi.Uint32>,
  ffi.Pointer<ffi.NativeType>,
  ffi.Pointer<ffi.Uint32>,
);

_RegGetValueDart? _regGetValue;

_RegGetValueDart? _lookup() {
  if (!YxPlatform.isWindows) return null;
  return _regGetValue ??= ffi.DynamicLibrary.open('advapi32.dll')
      .lookupFunction<_RegGetValueNative, _RegGetValueDart>('RegGetValueW');
}

/// `Internet Settings` 下和代理有关的四个值（原样；缺的、类型不对的不在表里）。
/// 非 Windows 平台、或者读不出来 → 空表。
Map<String, Object> readProxySettings() {
  final getValue = _lookup();
  if (getValue == null) return const {};
  try {
    return {
      if (_readDword(getValue, 'ProxyEnable') case final enabled?)
        'ProxyEnable': enabled,
      if (_readString(getValue, 'ProxyServer') case final server?)
        'ProxyServer': server,
      if (_readString(getValue, 'ProxyOverride') case final bypass?)
        'ProxyOverride': bypass,
      if (_readString(getValue, 'AutoConfigURL') case final script?)
        'AutoConfigURL': script,
    };
  } on Object {
    // 动态库 / 参数层面的问题（不该发生）：当系统代理没开，连接照常走直连。
    return const {};
  }
}

/// 把 `Internet Settings` 下那几个值变成 [SystemProxy]。系统代理关着时地址
/// 留空——关着的那个地址不该被任何人用上；例外名单和 PAC 地址照带（「连不上」
/// 的提示要说清楚原因）。
SystemProxy systemProxyFromValues(Map<String, Object> values) => SystemProxy(
      server: values['ProxyEnable'] == 1
          ? values['ProxyServer'] as String? ?? ''
          : '',
      bypass: values['ProxyOverride'] as String? ?? '',
      autoConfigUrl: values['AutoConfigURL'] as String? ?? '',
    );

/// 这台机器现在的系统代理设置（每次调用都重读注册表）。
SystemProxy readSystemProxy() => systemProxyFromValues(readProxySettings());

int? _readDword(_RegGetValueDart getValue, String name) => using((arena) {
      final subKey = _subKey.toNativeUtf16(allocator: arena);
      final value = name.toNativeUtf16(allocator: arena);
      final data = arena<ffi.Uint32>();
      final size = arena<ffi.Uint32>();
      size.value = 4;
      final status = getValue(_hkeyCurrentUser, subKey, value, _rrfRegDword,
          ffi.nullptr, data.cast<ffi.NativeType>(), size);
      return status == _errorSuccess ? data.value : null;
    });

String? _readString(_RegGetValueDart getValue, String name) => using((arena) {
      final subKey = _subKey.toNativeUtf16(allocator: arena);
      final value = name.toNativeUtf16(allocator: arena);
      final size = arena<ffi.Uint32>();
      // 先只问长度（缓冲区给 NULL）。
      var status = getValue(_hkeyCurrentUser, subKey, value, _rrfRegSz,
          ffi.nullptr, ffi.nullptr, size);
      if (status != _errorMoreData && status != _errorSuccess) return null;
      // 多留两个字节：值本身没带结尾的 0 时也不至于越界。
      final data = arena<ffi.Uint16>(size.value ~/ 2 + 1);
      status = getValue(_hkeyCurrentUser, subKey, value, _rrfRegSz, ffi.nullptr,
          data.cast<ffi.NativeType>(), size);
      if (status != _errorSuccess) return null;
      return data.cast<Utf16>().toDartString();
    });
