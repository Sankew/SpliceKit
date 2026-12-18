using System.Collections.Concurrent;
using System.Net.Sockets;
using System.Text;

namespace Loupedeck.FCPHapticsPlugin;

// Stand-ins for the service surface only. Load, Unload, the worker, stream
// reader, subscription and event dispatch all come from the production file.
public abstract class Plugin
{
    public abstract bool UsesApplicationApiOnly { get; }
    public abstract bool HasNoApplication { get; }
    public abstract void Load();
    public abstract void Unload();
    protected object Log => null;
    protected object Assembly => null;
    private readonly Events events = new();
    public Action ResolvingEvents = () => { };
    public Events PluginEvents
    {
        get
        {
            ResolvingEvents();
            return events;
        }
    }
}

public sealed class Events
{
    public Action<string> OnEvent = _ => { };
    public void AddEvent(string name, string title, string description) { }
    public void RaiseEvent(string name) => OnEvent(name);
}

static class PluginResources
{
    public static void Init(object assembly) { }
}

static class PluginLog
{
    public static readonly ConcurrentQueue<string> Warnings = new();
    public static void Init(object log) { }
    public static void Info(string message) { }
    public static void Warning(string message) => Warnings.Enqueue(message);
}

// No listener, service or real endpoint. Barriers control completion order.
sealed class Peer : MemoryStream
{
    public readonly ManualResetEventSlim Writing = new(), Reading = new(), Cancelled = new();
    public readonly TaskCompletionSource<string> Reply = new(TaskCreationOptions.RunContinuationsAsynchronously);
    public bool HoldWrite, DeliverAfterCancel;
    public string Subscription;
    public Thread Worker;
    public CancellationToken ReadToken;
    private int reads;

    public Stream Connect(TcpClient client, CancellationToken token)
    {
        Worker = Thread.CurrentThread;
        return this;
    }

    public override async ValueTask WriteAsync(ReadOnlyMemory<byte> data, CancellationToken token = default)
    {
        Subscription = Encoding.UTF8.GetString(data.Span);
        Writing.Set();
        if (HoldWrite) await Task.Delay(Timeout.Infinite, token);
    }

    public override async ValueTask<int> ReadAsync(Memory<byte> data, CancellationToken token = default)
    {
        if (++reads > 1) await Task.Delay(Timeout.Infinite, token);
        ReadToken = token;
        using var registration = token.Register(Cancelled.Set);
        Reading.Set();
        var line = await Reply.Task.WaitAsync(DeliverAfterCancel ? CancellationToken.None : token);
        return Encoding.UTF8.GetBytes(line.AsSpan(), data.Span);
    }
}

static class BridgeLifecycle
{
    const string Frame = "{\"method\":\"event\",\"params\":{\"type\":\"haptic\",\"name\":\"clip_snap\"}}\n";
    const int GuardMs = 5000;

    static void Check(bool condition, string message)
    {
        if (!condition) throw new Exception(message);
    }

    static void Wait(ManualResetEventSlim reached) =>
        Check(reached.Wait(GuardMs), "Worker failed to reach the expected operation");

    static void Stopped(Peer peer)
    {
        Check(!peer.Worker.IsAlive && !peer.CanRead, "Worker or stream survived unload");
        Check(PluginLog.Warnings.IsEmpty, string.Join("\n", PluginLog.Warnings));
    }

    static void FinalDeliveryAcrossReload()
    {
        using var old = new Peer();
        using var fresh = new Peer();
        using var resolving = new ManualResetEventSlim();
        using var release = new ManualResetEventSlim();
        int attempts = 0;
        var plugin = new FCPHapticsPlugin((client, token) =>
            (Interlocked.Increment(ref attempts) == 1 ? old : fresh).Connect(client, token));
        var names = new ConcurrentQueue<string>();
        plugin.PluginEvents.OnEvent = name =>
        {
            names.Enqueue(name);
            if (Thread.CurrentThread == fresh.Worker) plugin.Unload();
        };
        plugin.Load();
        Wait(old.Reading);
        using var cancelled = old.ReadToken.Register(old.Cancelled.Set);
        // The old implementation had already checked its token here, but
        // the vendor's RaiseEvent method has not yet been entered.
        plugin.ResolvingEvents = () =>
        {
            if (Thread.CurrentThread != old.Worker) return;
            resolving.Set();
            Wait(release);
        };
        old.Reply.SetResult(Frame);
        Wait(resolving);
        var stop = Task.Factory.StartNew(plugin.Unload, TaskCreationOptions.LongRunning);
        try
        {
            Wait(old.Cancelled);
            plugin.Load();
            Wait(fresh.Reading);
        }
        finally
        {
            release.Set();
        }
        Check(stop.Wait(GuardMs), "Unload stalled at final delivery");
        Stopped(old);
        Check(names.IsEmpty, "Old frame entered RaiseEvent after reload");
        fresh.Reply.SetResult(Frame + Frame);
        Check(fresh.Worker.Join(GuardMs) && names.SequenceEqual(new[] { "clip_snap" }),
              "Replacement callback failed to unload reentrantly");
        Stopped(fresh);
        Console.WriteLine("PASS final delivery rechecks generation and replacement can self-unload");
    }

    static void InFlightDelivery()
    {
        using var old = new Peer();
        using var fresh = new Peer();
        using var entered = new ManualResetEventSlim();
        using var release = new ManualResetEventSlim();
        int attempts = 0, callbacks = 0;
        var plugin = new FCPHapticsPlugin((client, token) =>
            (Interlocked.Increment(ref attempts) == 1 ? old : fresh).Connect(client, token));
        plugin.PluginEvents.OnEvent = _ =>
        {
            callbacks++;
            entered.Set();
            Check(release.Wait(3 * GuardMs), "Blocked vendor callback was never released");
            plugin.Unload();
        };
        plugin.Load();
        Wait(old.Reading);
        old.Reply.SetResult(Frame + Frame);
        Wait(entered);
        var reload = new Thread(plugin.Load) { IsBackground = true };
        try
        {
            // Hold an already-entered callback through the two-second join.
            var stop = Task.Factory.StartNew(plugin.Unload, TaskCreationOptions.LongRunning);
            Check(stop.Wait(GuardMs) && PluginLog.Warnings.TryDequeue(out var warning) &&
                  warning.Contains("did not stop"), "Unload must stay bounded during RaiseEvent");
            reload.Start();
            Check(SpinWait.SpinUntil(() => !reload.IsAlive ||
                  reload.ThreadState.HasFlag(ThreadState.WaitSleepJoin), GuardMs) &&
                  reload.IsAlive && attempts == 1, "Reload overtook an in-flight callback");
        }
        finally
        {
            release.Set();
        }
        Check(old.Worker.Join(GuardMs) && reload.Join(GuardMs) && callbacks == 1,
              "Reentrant unload deadlocked with reload or sent another event");
        Stopped(old);
        Wait(fresh.Reading);
        plugin.Unload();
        Stopped(fresh);
        Console.WriteLine("PASS bounded shutdown and ordered reload during an in-flight callback");
    }

    static int Main()
    {
        try
        {
            FinalDeliveryAcrossReload();
            InFlightDelivery();
            RunLifecycleCases();
            return 0;
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine($"FAIL {ex.Message}");
            return 1;
        }
    }

    static void RunLifecycleCases()
    {
        using var idle = new Peer();
        int attempts = 0;
        var plugin = new FCPHapticsPlugin((client, token) =>
        {
            Interlocked.Increment(ref attempts);
            return idle.Connect(client, token);
        });
        plugin.Load();
        Wait(idle.Reading);
        plugin.Load();
        plugin.Unload();
        plugin.Unload();
        Stopped(idle);
        Check(attempts == 1 && idle.Subscription.Contains("events.subscribe") &&
              idle.Subscription.Contains("\"haptic\"") && idle.Subscription.EndsWith('\n'), "Bad subscription");
        Console.WriteLine("PASS idle read and duplicate load/unload");

        using var connecting = new ManualResetEventSlim();
        Thread worker = null;
        System.Runtime.InteropServices.SafeHandle socket = null;
        plugin = new FCPHapticsPlugin((client, token) =>
        {
            worker = Thread.CurrentThread;
            socket = client.Client.SafeHandle;
            connecting.Set();
            token.WaitHandle.WaitOne();
            token.ThrowIfCancellationRequested();
            throw new Exception("Unexpected connect completion");
        });
        plugin.Load();
        Wait(connecting);
        plugin.Unload();
        Check(!worker.IsAlive && socket.IsClosed && PluginLog.Warnings.IsEmpty, "Connect survived unload");
        Console.WriteLine("PASS pending connect cancelled and socket disposed");

        using var writing = new Peer { HoldWrite = true };
        plugin = new FCPHapticsPlugin(writing.Connect);
        plugin.Load();
        Wait(writing.Writing);
        plugin.Unload();
        Stopped(writing);
        Check(!writing.Reading.IsSet, "Read after cancelled subscription");
        Console.WriteLine("PASS blocked subscription cancelled");

        // Simulate the connect deadline without a wall-clock network timeout.
        plugin = new FCPHapticsPlugin((_, _) =>
        {
            worker = Thread.CurrentThread;
            throw new OperationCanceledException();
        });
        plugin.Load();
        Check(SpinWait.SpinUntil(() => !PluginLog.Warnings.IsEmpty &&
              worker.ThreadState.HasFlag(ThreadState.WaitSleepJoin), GuardMs), "Missing retry wait");
        plugin.Unload();
        Check(!worker.IsAlive && PluginLog.Warnings.TryDequeue(out var warning) &&
              warning.Contains("TimeoutException") && PluginLog.Warnings.IsEmpty, "Retry survived unload");
        Console.WriteLine("PASS connect timeout enters cancellable retry");

        using var old = new Peer { DeliverAfterCancel = true };
        using var fresh = new Peer();
        using var raised = new ManualResetEventSlim();
        var names = new ConcurrentQueue<string>();
        attempts = 0;
        plugin = new FCPHapticsPlugin((client, token) =>
            (Interlocked.Increment(ref attempts) == 1 ? old : fresh).Connect(client, token));
        plugin.PluginEvents.OnEvent = name => { names.Enqueue(name); raised.Set(); };
        plugin.Load();
        Wait(old.Reading);
        var stopping = Task.Factory.StartNew(plugin.Unload, TaskCreationOptions.LongRunning);
        Wait(old.Cancelled);
        plugin.Load();
        Wait(fresh.Reading);
        old.Reply.SetResult(Frame);
        Check(stopping.Wait(GuardMs), "Unload and reload deadlocked");
        Stopped(old);
        Check(names.IsEmpty, "Cancelled worker delivered a late frame");
        fresh.Reply.SetResult(Frame);
        Wait(raised);
        plugin.Unload();
        Stopped(fresh);
        Check(names.SequenceEqual(new[] { "clip_snap" }), "Wrong event count after reload");
        Console.WriteLine("PASS late read suppressed and replacement remains live");

        using var concurrent = new Peer();
        plugin = new FCPHapticsPlugin(concurrent.Connect);
        plugin.Load();
        Wait(concurrent.Reading);
        using var start = new Barrier(4);
        var stops = Enumerable.Range(0, 4).Select(_ => Task.Factory.StartNew(() =>
        {
            Check(start.SignalAndWait(GuardMs), "Shutdown callers did not start together");
            plugin.Unload();
        }, TaskCreationOptions.LongRunning)).ToArray();
        Check(Task.WaitAll(stops, GuardMs), "Concurrent unload deadlocked");
        Stopped(concurrent);
        Console.WriteLine("PASS concurrent shutdown");

        using var reentrant = new Peer();
        plugin = new FCPHapticsPlugin(reentrant.Connect);
        int callbacks = 0;
        plugin.PluginEvents.OnEvent = _ => { callbacks++; plugin.Unload(); };
        plugin.Load();
        Wait(reentrant.Reading);
        reentrant.Reply.SetResult(Frame + Frame);
        Check(reentrant.Worker.Join(GuardMs) && callbacks == 1, "Self-join or stale buffered event");
        Stopped(reentrant);
        Console.WriteLine("PASS unload in callback suppresses the next buffered event");

        var opened = new ConcurrentBag<Peer>();
        plugin = new FCPHapticsPlugin((client, token) =>
        {
            var peer = new Peer();
            opened.Add(peer);
            return peer.Connect(client, token);
        });
        for (int i = 0; i < 16; ++i)
        {
            plugin.Load();
            plugin.Unload();
        }
        foreach (var peer in opened) Stopped(peer);
        Check(PluginLog.Warnings.IsEmpty, "Immediate unload stalled");
        Console.WriteLine("PASS immediate load/unload cycles");
    }
}
