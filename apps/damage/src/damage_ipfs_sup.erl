%% Copyright Steven Joseph. SPDX-License-Identifier: Apache-2.0
-module(damage_ipfs_sup).
-behaviour(supervisor).
-export([start_link/0, start_link/1, child_spec/0, init/1, sudarfs_enabled/0]).

start_link() -> start_link(damage_ipfs_config:load()).
start_link(Opts) -> supervisor:start_link({local, ?MODULE}, ?MODULE, Opts).
child_spec() ->
    #{
        id => ?MODULE,
        start => {?MODULE, start_link, []},
        restart => permanent,
        shutdown => infinity,
        type => supervisor,
        modules => [?MODULE]
    }.

init(Opts) ->
    C = damage_ipfs_config:normalize(Opts),
    SudarfsOpts = maps:get(sudarfs, C),
    SudarfsEnabled = maps:get(enabled, SudarfsOpts),
    %% Keep only a boolean, tagged with this supervisor incarnation. Reads
    %% cannot block behind a child restart and never reload application env.
    %% A stale value is ignored after this supervisor exits.
    case whereis(?MODULE) =:= self() of
        true -> persistent_term:put({?MODULE, sudarfs_enabled}, {self(), SudarfsEnabled});
        false -> ok
    end,
    KuboChildren =
        case maps:get(managed_kubo, C, false) of
            true ->
                [
                    #{
                        id => damage_ipfs_kubo,
                        start => {damage_ipfs_kubo, start_link, [C]},
                        restart => permanent,
                        shutdown => 15000,
                        type => worker,
                        modules => [damage_ipfs_kubo]
                    }
                ];
            false ->
                []
        end,
    Modules = [
        damage_ipfs_store,
        damage_ipfs_client,
        damage_ipfs_fetcher,
        damage_ipfs_pinner,
        damage_ipfs_reconciler,
        damage_ipfs_health,
        damage_ipfs_peers,
        %% Keep HTTP metadata/rate workers after the core IPFS services. A
        %% failure here must not restart client/fetch/pin infrastructure.
        damage_nip96_store,
        damage_blossom_rate
    ],
    ServiceChildren = [
        #{
            id => M,
            start => {M, start_link, [C]},
            restart => permanent,
            shutdown => 5000,
            type => worker,
            modules => callbacks(M)
        }
     || M <- Modules
    ],
    SudarfsChildren =
        case SudarfsEnabled of
            true ->
                [#{
                    id => sudarfs,
                    start => {sudarfs, start_link, [SudarfsOpts#{name => sudarfs}]},
                    restart => permanent,
                    shutdown => 5000,
                    type => worker,
                    modules => [sudarfs]
                }];
            false -> []
        end,
    {ok, {
        #{strategy => rest_for_one, intensity => 5, period => 30},
        %% The journal is last: its restart must not restart upload/fetch,
        %% pin retention or HTTP metadata workers.
        KuboChildren ++ ServiceChildren ++ SudarfsChildren
    }}.

sudarfs_enabled() ->
    case persistent_term:get({?MODULE, sudarfs_enabled}, undefined) of
        {Pid, Enabled} when is_pid(Pid) ->
            case whereis(?MODULE) of
                Pid -> Enabled;
                _ -> undefined
            end;
        _ -> undefined
    end.

callbacks(damage_ipfs_client) -> [damage_ipfs_queue];
callbacks(damage_ipfs_fetcher) -> [damage_ipfs_queue];
callbacks(damage_ipfs_store) -> [damage_ipfs_store];
callbacks(damage_nip96_store) -> [damage_nip96_store];
callbacks(damage_blossom_rate) -> [damage_blossom_rate];
callbacks(_) -> [damage_ipfs_loop].
