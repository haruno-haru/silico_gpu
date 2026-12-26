-module(silico_gpu).

-export([
    probe/0,
    probe/1,
    devices/0,
    devices/1,
    capabilities/0,
    capabilities/1,
    format_devices/0,
    format_devices/1,
    nif_loaded/0,
    normalize_raw/2
]).

-type method_opt() :: auto | nif | pure_erlang.
-type opts() :: #{
    method => method_opt(),
    nvml => boolean(),
    vulkan => boolean(),
    metal => boolean()
}.

-spec nif_loaded() -> boolean().
nif_loaded() ->
    (not silico_gpu_nif:nif_disabled()) andalso silico_gpu_nif:is_loaded().

%% Always probes live without caching because eGPUs, VFIO bindings, container
%% device permissions, and DVFS frequencies can change dynamically at runtime.
-spec probe() -> {ok, map()} | {error, term()}.
probe() ->
    probe(#{}).

-spec probe(opts()) -> {ok, map()} | {error, term()}.
probe(Opts) when is_map(Opts) ->
    case validate_opts(Opts) of
        {ok, Method, Nvml, Vulkan, Metal} -> do_probe(Method, Nvml, Vulkan, Metal);
        {error, _} = Err -> Err
    end.

-spec normalize_raw(map(), nif | pure_erlang) -> map().
normalize_raw(Raw, Method) ->
    silico_gpu_normalize:normalize(Raw, Method).

-spec devices() -> {ok, [map()]} | {error, term()}.
devices() ->
    devices(#{}).

-spec devices(map()) -> {ok, [map()]} | {error, term()}.
devices(#{vsn := _, probe := _, host := _, devices := Devs}) ->
    {ok, Devs};
devices(Opts) when is_map(Opts) ->
    case probe(Opts) of
        {ok, #{devices := Devs}} -> {ok, Devs};
        Err -> Err
    end.

-spec capabilities() -> {ok, map()} | {error, term()}.
capabilities() ->
    capabilities(#{}).

-spec capabilities(map()) -> {ok, map()} | {error, term()}.
capabilities(#{vsn := _, probe := _, host := _, devices := _} = Snap) ->
    {ok, silico_gpu_normalize:capabilities(Snap)};
capabilities(Opts) when is_map(Opts) ->
    case probe(Opts) of
        {ok, Snap} -> {ok, silico_gpu_normalize:capabilities(Snap)};
        Err -> Err
    end.

-spec format_devices() -> {ok, binary()} | {error, term()}.
format_devices() ->
    format_devices(#{}).

-spec format_devices(map()) -> {ok, binary()} | {error, term()}.
format_devices(#{vsn := _, probe := _, host := _, devices := _} = Snap) ->
    {ok, silico_gpu_normalize:format_devices(Snap)};
format_devices(Opts) when is_map(Opts) ->
    case probe(Opts) of
        {ok, Snap} -> {ok, silico_gpu_normalize:format_devices(Snap)};
        Err -> Err
    end.

%% ---------------- Option Validation & Live Dispatch ----------------

validate_opts(Opts) ->
    Unknown = lists:sort([
        K || K <- maps:keys(Opts),
             K =/= method, K =/= nvml, K =/= vulkan, K =/= metal
    ]),
    case Unknown of
        [_ | _] ->
            {error, {unknown_options, Unknown}};
        [] ->
            Method = maps:get(method, Opts, auto),
            Nvml = maps:get(nvml, Opts, false),
            Vulkan = maps:get(vulkan, Opts, false),
            Metal = maps:get(metal, Opts, false),
            validate_opt_values(Method, Nvml, Vulkan, Metal)
    end.

validate_opt_values(Method, Nvml, Vulkan, Metal) ->
    case validate_method(Method) of
        ok ->
            case validate_bool_opt(Nvml, invalid_nvml) of
                ok ->
                    case validate_bool_opt(Vulkan, invalid_vulkan) of
                        ok ->
                            case validate_bool_opt(Metal, invalid_metal) of
                                ok -> {ok, Method, Nvml, Vulkan, Metal};
                                Err -> Err
                            end;
                        Err ->
                            Err
                    end;
                Err ->
                    Err
            end;
        Err ->
            Err
    end.

validate_method(auto) -> ok;
validate_method(nif) -> ok;
validate_method(pure_erlang) -> ok;
validate_method(Other) -> {error, {invalid_method, Other}}.

validate_bool_opt(B, _ErrTag) when is_boolean(B) -> ok;
validate_bool_opt(Other, ErrTag) -> {error, {ErrTag, Other}}.

do_probe(pure_erlang, true, _Vulkan, _Metal) ->
    {error, nvml_requires_nif};
do_probe(pure_erlang, _Nvml, true, _Metal) ->
    {error, vulkan_requires_nif};
do_probe(pure_erlang, _Nvml, _Vulkan, true) ->
    {error, metal_requires_nif};
do_probe(Method, Nvml, Vulkan, Metal) ->
    case do_base_probe(Method) of
        {ok, Snap0, NifAvailable} ->
            Snap1 =
                case Nvml of
                    false -> Snap0;
                    true -> silico_gpu_nvml:enrich(Snap0, NifAvailable)
                end,
            Snap2 =
                case Vulkan of
                    false -> Snap1;
                    true -> silico_gpu_vulkan:enrich(Snap1, NifAvailable)
                end,
            Snap3 =
                case Metal of
                    false -> Snap2;
                    true -> silico_gpu_metal:enrich(Snap2, NifAvailable)
                end,
            {ok, Snap3};
        {error, _} = Err ->
            Err
    end.

do_base_probe(auto) ->
    case silico_gpu_nif:nif_disabled() of
        true ->
            wrap_pure_probe(probe_pure_erlang());
        false ->
            case silico_gpu_nif:probe_raw() of
                {ok, Raw} ->
                    {ok, silico_gpu_normalize:normalize(Raw, nif), true};
                {error, unsupported_os} ->
                    {error, unsupported_os};
                {error, _} ->
                    wrap_pure_probe(probe_pure_erlang())
            end
    end;
do_base_probe(nif) ->
    case silico_gpu_nif:nif_disabled() of
        true ->
            {error, nif_not_loaded};
        false ->
            case silico_gpu_nif:probe_raw() of
                {ok, Raw} -> {ok, silico_gpu_normalize:normalize(Raw, nif), true};
                {error, Reason} -> {error, Reason}
            end
    end;
do_base_probe(pure_erlang) ->
    wrap_pure_probe(probe_pure_erlang()).

wrap_pure_probe({ok, Snap}) -> {ok, Snap, false};
wrap_pure_probe({error, _} = Err) -> Err.

probe_pure_erlang() ->
    case silico_gpu_normalize:detect_host() of
        #{os := linux} ->
            case silico_gpu_linux_pure:probe_raw() of
                {ok, Raw} -> {ok, silico_gpu_normalize:normalize(Raw, pure_erlang)};
                {error, Reason} -> {error, Reason}
            end;
        #{os := macos} ->
            case silico_gpu_darwin_pure:probe_raw() of
                {ok, Raw} -> {ok, silico_gpu_normalize:normalize(Raw, pure_erlang)};
                {error, Reason} -> {error, Reason}
            end;
        _ ->
            {error, unsupported_os}
    end.
