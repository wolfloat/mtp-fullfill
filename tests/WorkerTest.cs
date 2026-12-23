// Copyright (c) 2026 wolfloat
// SPDX-License-Identifier: GPL-3.0-or-later

// 偽の機器を使って、書き込みの流れ（満タン・停止・切断など）を確かめる
using System;
using System.Collections.Generic;
using System.IO;
using MtpFullFill;

class FakePhone : IPhoneLink
{
    public long Free = 1300000;
    public bool HideFree, Refuse, Unplugged;
    public long MaxFile = long.MaxValue;
    public int UnplugAt = -1, RefuseAt = -1;
    public Action<int> OnCopy = delegate { };
    public Dictionary<string, long> Files = new Dictionary<string, long>();
    private DateTime until; private string name; private long size;

    public void Connect() { if (Unplugged) throw new InvalidOperationException("機器が見つかりません"); }
    public long FreeBytes() { return HideFree ? -1 : Free; }
    public void BeginCopy(string p)
    {
        OnCopy(Files.Count);
        if (Files.Count == UnplugAt) Unplugged = true;
        if (Files.Count == RefuseAt) Refuse = true;
        name = Path.GetFileName(p); size = new FileInfo(p).Length; until = DateTime.UtcNow.AddMilliseconds(60);
    }
    public bool CopyDialogOpen()
    {
        if (name == null) return false;
        if (DateTime.UtcNow < until) return true;
        if (!Unplugged && !Refuse && size <= MaxFile && size <= Free) { Files[name] = size; Free -= size; }
        name = null;
        return false;
    }
    public long SizeOf(string n) { long v; return Files.TryGetValue(n, out v) ? v : -1; }
    public void HardLink(string l, string s) { File.Copy(s, l); }
    public void KeepAwake(bool on) { }
}

static class WorkerTest
{
    static int failed;

    static void Case(string title, FakePhone p, FillResult want, long wantTotal, bool stopAfter2)
    {
        string dir = Path.Combine(Path.GetTempPath(), "fill_test_" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(dir);
        FillWorker w = new FillWorker(p, dir, 400000, true);
        w.MinSize = 50000; w.LeftoverLimit = 200000; w.PollMs = 10; w.IdleSeconds = 0.1;
        if (stopAfter2) p.OnCopy = delegate(int n) { if (n == 1) w.RequestStop(); };
        w.Run();
        bool clean = Directory.GetFileSystemEntries(dir).Length == 0;
        bool ok = w.Done && w.Result == want && w.TotalBytes == wantTotal && clean;
        if (!ok) failed++;
        Console.WriteLine("{0} {1}: {2} total={3} clean={4} {5}", ok ? "OK" : "NG", title, w.Result, w.TotalBytes, clean, w.Message);
        Directory.Delete(dir, true);
    }

    static int Main()
    {
        Case("満タン（空き容量がわかる）", new FakePhone(), FillResult.Full, 1300000, false);
        Case("満タン（空き容量がわからない）", new FakePhone { HideFree = true }, FillResult.Full, 1300000, false);
        Case("停止", new FakePhone(), FillResult.Stopped, 800000, true);
        Case("途中でUSBが抜けた", new FakePhone { UnplugAt = 1 }, FillResult.Error, 400000, false);
        Case("途中で書けなくなった", new FakePhone { RefuseAt = 1 }, FillResult.Error, 400000, false);
        Case("大きいファイルを置けない機器（FAT32など）", new FakePhone { MaxFile = 399999 }, FillResult.Full, 1300000, false);
        Case("最初から書けない", new FakePhone { Refuse = true }, FillResult.Error, 0, false);
        return failed;
    }
}
