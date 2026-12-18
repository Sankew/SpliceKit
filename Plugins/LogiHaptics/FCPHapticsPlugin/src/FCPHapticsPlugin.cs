namespace Loupedeck.FCPHapticsPlugin
{
    using System;
    using System.IO;
    using System.Net.Sockets;
    using System.Text;
    using System.Text.Json;
    using System.Threading;

    // FCPHaptics — bridge between SpliceKit (in Final Cut Pro) and Logi Options+.
    //
    // SpliceKit injects into FCP and exposes a JSON-RPC server on TCP 127.0.0.1:9876.
    // Its haptic-bridge swizzle observes every NSHapticFeedbackPerformer call and
    // broadcasts JSON-RPC notifications shaped like:
    //
    //   {"jsonrpc":"2.0","method":"event",
    //    "params":{"type":"haptic","name":"viewer_snap",
    //              "pattern":1,"performance_time":1,"caller_symbol":"…"}}
    //
    // This plugin maintains a persistent connection, subscribes to the "haptic"
    // event stream, and translates each notification into a PluginEvents.RaiseEvent
    // call. Logi Options+ then routes the event to whatever waveform the user has
    // mapped in src/package/events/extra/eventMapping.yaml — and the MX Master 4
    // delivers the corresponding tactile feedback.

    public class FCPHapticsPlugin : Plugin
    {
        // Universal plugin — tactile feedback only, no UI actions and no app binding.
        public override Boolean UsesApplicationApiOnly => true;
        public override Boolean HasNoApplication => true;

        // Match the symbolic event names emitted by SpliceKitHapticBridge.m.
        // Adding a new haptic site over there means: (a) add the symbol match
        // there, (b) declare it in DefaultEventSource.yaml, (c) map it in
        // eventMapping.yaml, (d) optionally tweak this set if you want to
        // suppress it before raising.
        private static readonly String[] KnownEvents = new[]
        {
            // Native FCP haptics observed via the AppKit performer swizzle.
            "viewer_snap",
            "title_drop_snap",
            "trim_limit",
            "jkl_pressure",

            // SpliceKit-added snap haptics (snappingCalc:… delegate hook).
            "clip_snap",
            "playhead_snap",

            "unknown",
        };

        private const String SpliceKitHost = "127.0.0.1";
        private const Int32 SpliceKitPort = 9876;
        private const Int32 ReconnectDelayMs = 3000;

        // Serialize publication of a new worker with the previous worker's
        // last delivery. Unload needs only _lifecycle, even during RaiseEvent.
        private readonly Object _delivery = new Object();
        private readonly Object _lifecycle = new Object();
        private readonly Func<TcpClient, CancellationToken, Stream> _connect;
        private CancellationTokenSource _cts;
        private Thread _bridgeThread;

        public FCPHapticsPlugin() : this(Connect) { }

        internal FCPHapticsPlugin(Func<TcpClient, CancellationToken, Stream> connect)
        {
            this._connect = connect;
            PluginLog.Init(this.Log);
            PluginResources.Init(this.Assembly);
        }

        public override void Load()
        {
            lock (this._delivery)
            lock (this._lifecycle)
            {
                if (this._cts is { IsCancellationRequested: false }) return;
                this.RegisterEvents();

                // Capture this load's source. A rapid unload/reload can replace
                // the fields before the new thread gets its first timeslice.
                var stop = new CancellationTokenSource();
                var worker = new Thread(() => this.BridgeLoop(stop))
                {
                    IsBackground = true,
                    Name = "FCPHaptics-Bridge",
                };
                try
                {
                    worker.Start();
                }
                catch
                {
                    stop.Dispose();
                    throw;
                }
                this._cts = stop;
                this._bridgeThread = worker;
            }
            PluginLog.Info($"FCPHaptics loaded — bridging SpliceKit {SpliceKitHost}:{SpliceKitPort} -> haptic events.");
        }

        private void RegisterEvents()
        {
            // Register every event up front. Logi Options+ will only fire haptics
            // for events that are both declared here AND mapped in
            // events/extra/eventMapping.yaml. Declarations are idempotent — a
            // duplicate AddEvent silently no-ops.
            // Native FCP haptics — observed via the AppKit performer swizzle.
            this.PluginEvents.AddEvent("viewer_snap",
                "Viewer Snap",
                "Viewer canvas snap line crossed (transform/crop/title handle).");
            this.PluginEvents.AddEvent("title_drop_snap",
                "Title Drop Snap",
                "Title drag-into-timeline highlight snapped to a new alignment.");
            this.PluginEvents.AddEvent("trim_limit",
                "Trim Limit",
                "Trim or roll edge first hits a constraint (out of media handles).");
            this.PluginEvents.AddEvent("jkl_pressure",
                "J/K/L Pressure Step",
                "Force Touch transport button stepped to a new playback rate bucket.");

            // SpliceKit-added snap haptics — covers FCP's snap surface that
            // wasn't natively haptic'd (clip-body snap, playhead snap, etc.).
            this.PluginEvents.AddEvent("clip_snap",
                "Clip Snap",
                "A clip dragged on the timeline snapped to an edit point, marker, or other target.");
            this.PluginEvents.AddEvent("playhead_snap",
                "Playhead Snap",
                "The playhead (or skim playhead) snapped to a clip edge, marker, or range edge.");

            // Catch-all for unrecognised classifications.
            this.PluginEvents.AddEvent("unknown",
                "Unknown FCP Haptic",
                "FCP fired a haptic from an unrecognised call site — useful for discovery.");
        }

        public override void Unload()
        {
            Thread worker;
            lock (this._lifecycle)
            {
                worker = this._bridgeThread;
                this._cts?.Cancel();
            }

            // A vendor callback can itself request unload. Never join our own
            // thread or block the service indefinitely on an external callback.
            if (worker != null && worker != Thread.CurrentThread && !worker.Join(2000))
            {
                PluginLog.Warning("Haptic bridge did not stop within two seconds of cancellation.");
            }
        }

        // Persistent connection loop. Connects, subscribes, reads NDJSON until
        // the socket closes or an error occurs, then sleeps before reconnecting.
        // The plugin keeps running across SpliceKit restarts (FCP relaunches).
        private void BridgeLoop(CancellationTokenSource stop)
        {
            var token = stop.Token;
            try
            {
                while (!token.IsCancellationRequested)
                {
                    try
                    {
                        this.RunOneConnection(token);
                    }
                    catch (Exception) when (token.IsCancellationRequested)
                    {
                        return;
                    }
                    catch (Exception ex)
                    {
                        PluginLog.Warning($"Bridge connection error: {ex.GetType().Name}: {ex.Message}");
                    }

                    if (token.WaitHandle.WaitOne(ReconnectDelayMs)) return;
                }
            }
            catch (ThreadInterruptedException)
            {
                // Preserve shutdown by interrupt during the retry wait.
                return;
            }
            finally
            {
                lock (this._lifecycle)
                {
                    // An earlier worker finishing must not detach its replacement.
                    if (this._cts == stop)
                    {
                        this._cts = null;
                        this._bridgeThread = null;
                    }
                    stop.Dispose();
                }
            }
        }

        private static Stream Connect(TcpClient client, CancellationToken token)
        {
            client.ConnectAsync(SpliceKitHost, SpliceKitPort, token).AsTask().GetAwaiter().GetResult();
            client.NoDelay = true;
            return client.GetStream();
        }

        private Stream OpenStream(TcpClient client, CancellationToken token)
        {
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
            deadline.CancelAfter(2000);
            try
            {
                return this._connect(client, deadline.Token);
            }
            catch (OperationCanceledException) when (!token.IsCancellationRequested)
            {
                throw new TimeoutException($"Couldn't connect to SpliceKit at {SpliceKitHost}:{SpliceKitPort} within 2s.");
            }
        }

        private void RunOneConnection(CancellationToken token)
        {
            using var client = new TcpClient();
            using var stream = this.OpenStream(client, token);
            token.ThrowIfCancellationRequested();
            using var reader = new StreamReader(stream, new UTF8Encoding(false));

            // Subscribe to the haptic event stream. SpliceKit's events.subscribe
            // installs a per-connection allowlist; without it we'd receive zero
            // notifications even though they're being broadcast.
            var subscribeRequest = JsonSerializer.Serialize(new
            {
                jsonrpc = "2.0",
                id = 1,
                method = "events.subscribe",
                @params = new { patterns = new[] { "haptic" } }
            });
            var subscribeBytes = Encoding.UTF8.GetBytes(subscribeRequest + "\n");
            stream.WriteAsync(subscribeBytes.AsMemory(), token).AsTask().GetAwaiter().GetResult();
            token.ThrowIfCancellationRequested();
            PluginLog.Info("Subscribed to SpliceKit haptic event stream.");

            while (!token.IsCancellationRequested)
            {
                var line = reader.ReadLineAsync(token).AsTask().GetAwaiter().GetResult();
                if (line == null || token.IsCancellationRequested) return;
                this.HandleLine(line, token);
            }
        }

        private void HandleLine(String line, CancellationToken token)
        {
            if (String.IsNullOrWhiteSpace(line)) return;

            JsonDocument doc;
            try
            {
                doc = JsonDocument.Parse(line);
            }
            catch (JsonException)
            {
                // Don't dump the whole line in logs — caller_symbol can include
                // mangled FCP method names that confuse downstream tooling.
                PluginLog.Warning($"Skipping malformed JSON-RPC frame ({line.Length} chars).");
                return;
            }

            using (doc)
            {
                if (!doc.RootElement.TryGetProperty("method", out var methodEl)) return;
                if (methodEl.GetString() != "event") return;
                if (!doc.RootElement.TryGetProperty("params", out var paramsEl)) return;
                if (paramsEl.ValueKind != JsonValueKind.Object) return;
                if (!paramsEl.TryGetProperty("type", out var typeEl)) return;
                if (typeEl.GetString() != "haptic") return;

                var name = paramsEl.TryGetProperty("name", out var nameEl)
                    ? nameEl.GetString() : "unknown";
                if (String.IsNullOrEmpty(name)) name = "unknown";

                if (Array.IndexOf(KnownEvents, name) < 0)
                {
                    // Unknown name — Logi Options+ will silently drop it without
                    // a YAML mapping, so coerce to the catch-all event.
                    PluginLog.Info($"Mapping unrecognised haptic name '{name}' to 'unknown'.");
                    name = "unknown";
                }

                if (token.IsCancellationRequested) return;
                try
                {
                    // Resolving the vendor property can race a reload. Check
                    // the generation after resolution, before committing to
                    // the callback. Keep _lifecycle free during RaiseEvent.
                    var events = this.PluginEvents;
                    lock (this._delivery)
                    {
                        lock (this._lifecycle)
                        {
                            if (token.IsCancellationRequested || this._cts?.Token != token) return;
                        }
                        events.RaiseEvent(name);
                    }
                }
                catch (Exception ex)
                {
                    PluginLog.Warning($"RaiseEvent('{name}') failed: {ex.Message}");
                }
            }
        }
    }
}
