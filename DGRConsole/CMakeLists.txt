cmake_minimum_required(VERSION 3.20)
project(DGRConsole LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

set(IMGUI_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../debug/build_imgui/imgui" CACHE PATH "Path to Dear ImGui root")

if(NOT EXISTS "${IMGUI_DIR}/imgui.h")
    message(FATAL_ERROR "Dear ImGui not found at ${IMGUI_DIR}. Clone https://github.com/ocornut/imgui.git there.")
endif()

add_executable(DGRConsole WIN32
    main.cpp
    "${IMGUI_DIR}/imgui.cpp"
    "${IMGUI_DIR}/imgui_draw.cpp"
    "${IMGUI_DIR}/imgui_tables.cpp"
    "${IMGUI_DIR}/imgui_widgets.cpp"
    "${IMGUI_DIR}/backends/imgui_impl_win32.cpp"
    "${IMGUI_DIR}/backends/imgui_impl_opengl3.cpp"
)

target_include_directories(DGRConsole PRIVATE
    "${IMGUI_DIR}"
    "${IMGUI_DIR}/backends"
)

target_compile_definitions(DGRConsole PRIVATE
    UNICODE
    _UNICODE
    NOMINMAX
    WIN32_LEAN_AND_MEAN
)

target_link_libraries(DGRConsole PRIVATE
    opengl32
    gdi32
    user32
    dwmapi
)

if(MSVC)
    target_compile_options(DGRConsole PRIVATE /W3 /O2 /utf-8)
endif()
