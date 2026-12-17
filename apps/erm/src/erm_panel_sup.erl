%% The desktop owns this supervisor. The user's main ERM VM can restart
%% without dropping the workspace strip, tray selections or struts.
-module(erm_panel_sup).
-behaviour(supervisor).
-behaviour(application).
-export([start/2,stop/1]).
-export([start_link/1, init/1, boot/0, renderer/1]).

start(_Type,[]) -> boot().
stop(_) -> ok.

start_link(Mode) -> supervisor:start_link({local, ?MODULE}, ?MODULE, Mode).

boot() -> start_link(renderer(erm_panel)).

renderer(Role) when Role =:= erm_panel; Role =:= erm_menu; Role =:= erm_portal ->
    %% Only the dedicated, initially undistributed VM may configure its
    %% own loopback C-node connection. Never change a running ERM's cookie.
    nonode@nohost = node(),
    application:set_env(kernel, inet_dist_use_interface, {127,0,0,1}),
    application:set_env(kernel, dist_auto_connect, never),
    application:set_env(kernel, connect_all, false),
    {ok,_} = erm_dm_ops:run("epmd", ["-daemon","-address","127.0.0.1"], 5000),
    Suffix = os:getpid() ++ "@127.0.0.1",
    Prefix = atom_to_list(Role),
    Node = list_to_atom(Prefix ++ "_" ++ Suffix),
    Native = list_to_atom(Prefix ++ "_ui_" ++ Suffix),
    {ok,_} = net_kernel:start(Node, #{name_domain => longnames}),
    ok = net_kernel:allow([Native]),
    Cookie = binary:encode_hex(crypto:strong_rand_bytes(32)),
    true = erlang:set_cookie(node(), binary_to_atom(Cookie)),
    %% EWMH and XEmbed work in root pixels. Limit these environment
    %% overrides to our renderer, including on a mixed-DPI desktop.
    Port = #{cnode_node => Native, use_erm_display => false,
             env => [{"GDK_BACKEND","x11"},{"GTK_CSD","0"},{"GDK_SCALE","1"},
                     {"GDK_DPI_SCALE","1"}]},
    #{mode => local_cnode, port => Port}.

init(Mode) ->
    Renderer = case Mode of
        shared -> [];
        Gtk -> [#{id => gtknode4_sup, type => supervisor, shutdown => infinity,
                  start => {gtknode4_sup,start_link,[Gtk]}}]
    end,
    Flags = #{strategy => rest_for_one, intensity => 4, period => 20,
              auto_shutdown => any_significant},
    %% The dock must be torn down before the XEmbed manager or GTK exits.
    Ui = (child(erm_panel))#{significant => true, restart => transient},
    {ok, {Flags, [child(erm_panel_x11)] ++ Renderer ++
          [child(erm_panel_hlwm), child(erm_panel_sni), child(erm_panel_kdeconnect), Ui]}}.

child(M) -> #{id => M, start => {M,start_link,[]}}.
