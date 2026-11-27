include(FetchContent)
FetchContent_Declare(Catch2 GIT_REPOSITORY https://github.com/catchorg/Catch2.git GIT_TAG <PIN_ME>)
FetchContent_MakeAvailable(Catch2)

file(GLOB_RECURSE YINXIA_TEST_SOURCES CONFIGURE_DEPENDS *.cpp)
add_executable(yinxia_core_tests ${YINXIA_TEST_SOURCES})
target_link_libraries(yinxia_core_tests PRIVATE yinxia_core_static Catch2::Catch2WithMain)

include(CTest)
include(Catch)
catch_discover_tests(yinxia_core_tests)
