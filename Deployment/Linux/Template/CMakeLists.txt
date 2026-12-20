cmake_minimum_required(VERSION 3.25)
project(ServerKitApp LANGUAGES C OBJC)
find_package(ServerKit @PROJECT_VERSION@ EXACT CONFIG REQUIRED)
include("${ServerKit_DIR}/ServerKitApp.cmake")
