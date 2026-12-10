load("@rules_cc//cc:action_names.bzl", "ACTION_NAMES")
load("@rules_cc//cc:cc_toolchain_config_lib.bzl", "feature", "flag_group", "flag_set", "tool_path", "with_feature_set")

# Bazel 9 removed the native `cc_common` and `CcToolchainConfigInfo` globals; both now come
# from rules_cc, which re-exports them from //cc:defs.bzl for every supported Bazel version.
load("@rules_cc//cc:defs.bzl", "CcToolchainConfigInfo", "cc_common")

def wrapper_path(ctx, tool):
    return tool_path(name = tool, path = ctx.attr.wrapper_path + tool)

def _repo_relative_isystem_flags(repo_target, paths):
    # repo_target.label.workspace_root resolves to the on-disk path of the repo
    # (e.g. "external/<name>") regardless of how Bazel names/lays out external
    # repos (WORKSPACE vs bzlmod canonical names, sibling repository layout, etc.),
    # so paths built this way stay correct across those variations.
    repo_root = repo_target.label.workspace_root
    flags = []
    for path in paths:
        flags.append("-isystem")
        flags.append(repo_root + "/" + path)
    return flags

def _impl(ctx):
    tool_paths = [
        wrapper_path(ctx, "gcc"),
        wrapper_path(ctx, "ld"),
        wrapper_path(ctx, "ar"),
        wrapper_path(ctx, "as"),
        wrapper_path(ctx, "cpp"),
        wrapper_path(ctx, "gcov"),
        wrapper_path(ctx, "nm"),
        wrapper_path(ctx, "objdump"),
        wrapper_path(ctx, "strip"),
    ]

    include_flags = _repo_relative_isystem_flags(ctx.attr.sysroot, ctx.attr.include_paths)
    if ctx.attr.libc_headers:
        include_flags += _repo_relative_isystem_flags(ctx.attr.libc_headers, ctx.attr.libc_include_paths)

    linker_flags = [
        "-lstdc++",
        "-lm",
        "-fuse-ld=gold",  # Required for supports_start_end_lib_feature
    ]

    if ctx.attr.target_cpu == "aarch64":
        # Required when using -fuse-ld=gold, to avoid:
        # https://stackoverflow.com/questions/77239349/internal-error-in-gold-happens-sporadically
        linker_flags.append("-Wl,--no-fix-cortex-a53-843419")

    opt_feature_flags = [
        "-g0",
        "-O2",
        "-U_FORTIFY_SOURCE",  # Defined by default in Ubuntu gcc, undefine so we can re-define
        "-D_FORTIFY_SOURCE=1",
        "-DNDEBUG",
        "-ffunction-sections",
        "-fdata-sections",
    ]

    dbg_feature_flags = [
        "-g",
        "-fPIC",
    ]

    fastbuild_feature_flags = [
        "-fPIC",
    ]

    opt_feature = feature(name = "opt")
    dbg_feature = feature(name = "dbg")
    fastbuild_feature = feature(name = "fastbuild")

    all_compile_actions = [
        ACTION_NAMES.c_compile,
        ACTION_NAMES.cpp_compile,
        ACTION_NAMES.linkstamp_compile,
        ACTION_NAMES.assemble,
        ACTION_NAMES.preprocess_assemble,
        ACTION_NAMES.cpp_header_parsing,
        ACTION_NAMES.cpp_module_compile,
        ACTION_NAMES.cpp_module_codegen,
        ACTION_NAMES.clif_match,
        ACTION_NAMES.lto_backend,
    ]

    compile_flag_sets = []

    compile_flag_sets.append(
        flag_set(
            actions = all_compile_actions,
            flag_groups = [
                flag_group(flags = include_flags),
            ],
        ),
    )

    compile_flag_sets.append(
        flag_set(
            actions = all_compile_actions,
            flag_groups = [
                flag_group(flags = opt_feature_flags),
            ],
            with_features = [with_feature_set(features = ["opt"])],
        ),
    )

    compile_flag_sets.append(
        flag_set(
            actions = all_compile_actions,
            flag_groups = [
                flag_group(flags = dbg_feature_flags),
            ],
            with_features = [with_feature_set(features = ["dbg"])],
        ),
    )

    compile_flag_sets.append(
        flag_set(
            actions = all_compile_actions,
            flag_groups = [
                flag_group(flags = fastbuild_feature_flags),
            ],
            with_features = [with_feature_set(features = ["fastbuild"])],
        ),
    )

    # Copied from the auto-configured @local_config_cc//:local toolchain, they're
    # intended to make C++ builds deterministic:
    unfiltered_compile_flags = [
        # Without this, gcc writes canonicalized (symlink-resolved, absolute) paths for system
        # headers into the .d files Bazel reads to check that every included header is a declared
        # input. Headers reached through -isystem count as system headers, so this matters for the
        # sysroot and libc includes above, and for every external repo once external_include_paths
        # is enabled. The auto-configured toolchain adds it too.
        "-fno-canonical-system-headers",
        "-Wno-builtin-macro-redefined",
        "-D__DATE__=\"redacted\"",
        "-D__TIMESTAMP__=\"redacted\"",
        "-D__TIME__=\"redacted\"",
    ]

    unfiltered_compile_flags_feature = feature(
        name = "unfiltered_compile_flags",
        enabled = True,
        flag_sets = [
            flag_set(
                actions = all_compile_actions,
                flag_groups = ([
                    flag_group(
                        flags = unfiltered_compile_flags,
                    ),
                ]),
            ),
        ],
    )

    toolchain_compiler_flags = feature(
        name = "compiler_flags",
        enabled = True,
        flag_sets = compile_flag_sets,
    )

    toolchain_linker_flags = feature(
        name = "linker_flags",
        enabled = True,
        flag_sets = [
            flag_set(
                actions = [
                    ACTION_NAMES.cpp_link_executable,
                    ACTION_NAMES.cpp_link_dynamic_library,
                    ACTION_NAMES.cpp_link_nodeps_dynamic_library,
                ],
                flag_groups = [
                    flag_group(flags = linker_flags),
                ],
            ),
        ],
    )

    # Opt-in (--features=external_include_paths): passes the include directories of external
    # repos with -isystem rather than -I/-iquote, so warnings in third-party headers don't fail
    # first-party compiles under -Werror. Mirrors the feature in rules_cc's
    # unix_cc_toolchain_config.bzl; Bazel provides the external_include_paths variable.
    external_include_paths_feature = feature(
        name = "external_include_paths",
        flag_sets = [
            flag_set(
                actions = [
                    ACTION_NAMES.preprocess_assemble,
                    ACTION_NAMES.linkstamp_compile,
                    ACTION_NAMES.c_compile,
                    ACTION_NAMES.cpp_compile,
                    ACTION_NAMES.cpp_header_parsing,
                    ACTION_NAMES.cpp_module_compile,
                    ACTION_NAMES.clif_match,
                ],
                flag_groups = [
                    flag_group(
                        flags = ["-isystem", "%{external_include_paths}"],
                        iterate_over = "external_include_paths",
                        expand_if_available = "external_include_paths",
                    ),
                ],
            ),
        ],
    )

    supports_pic_feature = feature(
        name = "supports_pic",
        enabled = True,
    )

    prefer_pic_for_opt_binaries_feature = feature(
        name = "prefer_pic_for_opt_binaries",
        enabled = False,
    )

    supports_start_end_lib_feature = feature(
        name = "supports_start_end_lib",
        enabled = True,
    )

    return cc_common.create_cc_toolchain_config_info(
        ctx = ctx,
        toolchain_identifier = ctx.attr.toolchain_identifier,
        host_system_name = ctx.attr.host_system_name,
        target_system_name = ctx.attr.target_system_name,
        target_cpu = ctx.attr.target_cpu,  # target_cpu field is used to construct the _solib path
        target_libc = "gcc",
        # The compiler family, not the archive name: @rules_cc//cc/compiler:gcc matches on
        # this value, and BCR modules select on it to pick gcc-specific flags and sources.
        compiler = "gcc",
        abi_version = "gnu",
        abi_libc_version = ctx.attr.gcc_version,
        tool_paths = tool_paths,
        features = [
            opt_feature,
            dbg_feature,
            fastbuild_feature,
            # Before toolchain_compiler_flags, so external repos' -isystem directories are searched
            # before the sysroot's. After it, glibc's error.h shadows osqp's include/private/error.h.
            external_include_paths_feature,
            toolchain_compiler_flags,
            toolchain_linker_flags,
            supports_pic_feature,  # Allows bazel to choose when to add -fPIC, needed for python bindings
            prefer_pic_for_opt_binaries_feature,
            supports_start_end_lib_feature,  # Faster builds by linking .o files rather than building static libraries
            unfiltered_compile_flags_feature,
        ],
    )

cc_linux_gnu_config = rule(
    implementation = _impl,
    attrs = {
        "toolchain_identifier": attr.string(default = ""),
        "host_system_name": attr.string(default = ""),
        "target_system_name": attr.string(default = "aarch64-linux-gnu"),
        "target_cpu": attr.string(default = "aarch64"),  # Used to construct _solib path
        "sysroot": attr.label(mandatory = True),  # Anchor target used to locate the gcc archive repo's on-disk path
        "include_paths": attr.string_list(default = []),  # Relative to sysroot's repo root
        "libc_headers": attr.label(),  # Anchor target used to locate the linux-libc repo's on-disk path
        "libc_include_paths": attr.string_list(default = []),  # Relative to libc_headers' repo root
        "wrapper_path": attr.string(default = ""),
        "gcc_version": attr.string(default = ""),
    },
    provides = [CcToolchainConfigInfo],
)
