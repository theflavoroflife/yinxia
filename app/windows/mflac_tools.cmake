# Windows x64 的 MFLAC 导入组件（design.md §6.6）。构建时取固定的官方
# Release，校验后安装到 exe 旁，运行时无需下载或配置路径。
include(FetchContent)
if(POLICY CMP0135)
  cmake_policy(SET CMP0135 NEW)
endif()

function(yinxia_mflac_archive out repo version filename)
  if(DEFINED ENV{YINXIA_MFLAC_ARCHIVE_DIR})
    set(url "$ENV{YINXIA_MFLAC_ARCHIVE_DIR}/${filename}")
  else()
    set(url "https://git.um-react.app/um/${repo}/releases/download/${version}/${filename}")
  endif()
  set(${out} "${url}" PARENT_SCOPE)
endfunction()

yinxia_mflac_archive(_um_url cli v0.2.20 um-windows-amd64-v0.2.20.zip)
yinxia_mflac_archive(_qmpc_url qmpc-mmkv v1.0.4 qmpc-mmkv-cli-v1.0.4-amd64.zip)
FetchContent_Declare(yinxia_um
  URL "${_um_url}"
  URL_HASH SHA256=a539b4f0ccb2c3238f977218693a99682d170eb700b012cf447f6f1cfe82cf88
  TLS_VERIFY ON TIMEOUT 60)
FetchContent_Declare(yinxia_qmpc
  URL "${_qmpc_url}"
  URL_HASH SHA256=818e3d444bbcddecf958c886b1a97c2ad46cb8c175dfc39429d7fa61e583ff8d
  TLS_VERIFY ON TIMEOUT 60)
FetchContent_MakeAvailable(yinxia_um yinxia_qmpc)

set(_mflac_destination "${INSTALL_BUNDLE_LIB_DIR}/mflac-tools")
install(FILES "${yinxia_um_SOURCE_DIR}/um.exe"
  "${yinxia_qmpc_SOURCE_DIR}/qmpc-mmkv-cli.exe"
  DESTINATION "${_mflac_destination}" COMPONENT Runtime)
install(FILES "${yinxia_um_SOURCE_DIR}/LICENSE"
  DESTINATION "${_mflac_destination}" RENAME um-LICENSE.txt COMPONENT Runtime)
install(FILES "${yinxia_qmpc_SOURCE_DIR}/LICENSE.txt"
  DESTINATION "${_mflac_destination}" RENAME qmpc-LICENSE.txt COMPONENT Runtime)
install(FILES "${yinxia_qmpc_SOURCE_DIR}/credits.txt"
  DESTINATION "${_mflac_destination}" RENAME qmpc-credits.txt COMPONENT Runtime)
