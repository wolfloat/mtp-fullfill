// Copyright (c) 2026 wolfloat
// SPDX-License-Identifier: GPL-3.0-or-later

using System;
using System.Collections.Generic;
using System.IO;
using System.Threading;

namespace MtpFullFill
{
    /// <summary>機器とWindowsに触る部分。テストでは偽物に差し替える。</summary>
    public interface IPhoneLink
    {
        /// <summary>機器の保存先につなぐ（つなぎ直しにも使う）。だめなら例外。</summary>
        void Connect();
        /// <summary>空き容量。取れなければ -1。</summary>
        long FreeBytes();
        /// <summary>コピーを始める（終わるのは待たない）。</summary>
        void BeginCopy(string path);
        /// <summary>機器側のファイルの大きさ。無ければ -1。</summary>
        long SizeOf(string name);
        /// <summary>Windowsのコピー画面が出ているか。</summary>
        bool CopyDialogOpen();
        void HardLink(string link, string source);
        void KeepAwake(bool on);
    }

    public enum FillResult { Full, Stopped, Error }

    public sealed class FillWorker
    {
        public const long MB = 1024L * 1024L;
        public const long GB = 1024L * MB;

        private readonly IPhoneLink phone;
        private readonly string workBase;
        private readonly bool random;
        private readonly long firstSize;
        private readonly object gate = new object();
        private readonly Queue<string> log = new Queue<string>();
        private readonly ManualResetEvent never = new ManualResetEvent(false);

        // テストで小さくできるように、公開している
        public long MinSize = 128 * MB;
        public long LeftoverLimit = 1 * GB;
        public long PcReserve = 100 * MB;
        public int PollMs = 1000;
        public double IdleSeconds = 20;

        private volatile bool stop;
        private volatile bool done;
        private long total;
        private int count;
        private long free0 = -1;
        private string status = "準備中";

        public FillWorker(IPhoneLink phone, string workBase, long fileSize, bool random)
        {
            this.phone = phone;
            this.workBase = workBase;
            this.firstSize = fileSize;
            this.random = random;
            Message = "";
        }

        public FillResult Result { get; private set; }
        public string Message { get; private set; }
        public bool Done { get { return done; } }
        public long TotalBytes { get { return Interlocked.Read(ref total); } }
        public int Count { get { return Thread.VolatileRead(ref count); } }
        public long InitialFree { get { return Interlocked.Read(ref free0); } }
        public string Status
        {
            get { lock (gate) { return status; } }
            private set { lock (gate) { status = value; } }
        }

        public void RequestStop() { stop = true; }

        public string[] TakeLog()
        {
            lock (gate)
            {
                string[] lines = log.ToArray();
                log.Clear();
                return lines;
            }
        }

        private void Log(string format, params object[] args)
        {
            string line = "[" + DateTime.Now.ToString("HH:mm:ss") + "] " + string.Format(format, args);
            lock (gate) { log.Enqueue(line); }
        }

        // STAスレッドでCOMの通知を止めないために、Sleepではなく待機ハンドルを使う
        private void Pause(int ms) { never.WaitOne(ms); }

        public void Run()
        {
            string runDir = null;
            try
            {
                try { phone.KeepAwake(true); } catch { }
                string token = DateTime.Now.ToString("MMddHHmmss");
                runDir = Path.Combine(workBase, "mtp_fill_" + token);
                Result = Fill(token, runDir);
            }
            catch (OperationCanceledException)
            {
                Result = FillResult.Stopped;
            }
            catch (Exception ex)
            {
                Result = FillResult.Error;
                Message = ex.Message;
                Log("エラー: {0}", ex.Message);
            }
            finally
            {
                CleanUp(runDir);
                try { phone.KeepAwake(false); } catch { }
                done = true;
            }
        }

        private FillResult Fill(string token, string runDir)
        {
            Status = "機器に接続しています";
            phone.Connect();
            long free = phone.FreeBytes();
            if (free > 0)
            {
                Interlocked.Exchange(ref free0, free);
                Log("機器の空き容量: 約 {0:N1} GB", (double)free / GB);
            }
            else
            {
                Log("機器の空き容量は取得できませんでした。進み具合は、書き込み合計で表示します。");
            }

            Directory.CreateDirectory(runDir);
            Log("PCの作業フォルダ: {0}", runDir);

            long size = firstSize;
            long sourceSize = 0;
            string source = null;
            int n = 0;

            while (!stop)
            {
                // 残りがわかるときは、残りより大きいファイルを使わない
                long left = EstimatedLeft();
                while (left >= 0 && size > MinSize && size > left) size = Half(size);

                if (sourceSize != size)
                {
                    foreach (string f in Directory.GetFiles(runDir)) TryDelete(f);
                    source = Path.Combine(runDir, "src_" + size + ".bin");
                    Status = string.Format("ダミーファイルを作っています（{0:N0} MB）", size / MB);
                    Log("ダミーファイルを作ります: {0:N0} MB", size / MB);
                    CreateDummy(source, size);
                    sourceSize = size;
                }

                WaitForDialogs();
                if (stop) break;

                // 中身は同じ1個のファイルのまま、毎回ちがう名前をつける
                n++;
                string name = string.Format("dummy_{0}_{1:D4}", token, n);
                string link = Path.Combine(runDir, name);
                phone.HardLink(link, source);

                Status = string.Format("コピー中: {0}（{1:N0} MB）", name, size / MB);
                DateTime t0 = DateTime.UtcNow;
                phone.BeginCopy(link);

                if (WaitCopy(name, link, size))
                {
                    double sec = Math.Max(0.1, (DateTime.UtcNow - t0).TotalSeconds);
                    Interlocked.Add(ref total, size);
                    Interlocked.Increment(ref count);
                    Log("完了: {0}（{1:N0} MB, {2:N0} MB/秒）", name, size / MB, (double)size / MB / sec);
                    TryDelete(link);
                    continue;
                }

                Log("書き込めませんでした: {0}（{1:N0} MB）", name, size / MB);
                if (stop) break;

                // 満タンなのか、接続が切れたのかを区別する。切れていれば、ここで例外になる
                phone.Connect();

                // 最初の1個で失敗しても、小さくして試す（FAT32の機器は4GBのファイルを置けない）
                if (size <= MinSize) return Judge();

                size = Half(size);
                Log("ファイルを小さくして続けます: {0:N0} MB", size / MB);
            }
            return FillResult.Stopped;
        }

        /// <summary>最小のファイルも書けなくなったとき、本当に満タンかを確かめる。</summary>
        private FillResult Judge()
        {
            if (TotalBytes == 0)
                throw new InvalidOperationException("何も書き込めませんでした。機器のロック解除、USBの「ファイル転送」、空き容量を確認してください。");

            long left = EstimatedLeft();
            long now = phone.FreeBytes();
            // Windowsが古い値を返すことがあるので、小さいほうを使う
            if (now >= 0 && now < left) left = now;
            if (left > LeftoverLimit)
                throw new InvalidOperationException(string.Format("まだ約 {0:N1} GB 空いているはずですが、書き込めなくなりました。機器のロックと接続を確認して、もう一度「開始」を押すと続きから埋められます。", (double)left / GB));
            return FillResult.Full;
        }

        private long EstimatedLeft()
        {
            long f = InitialFree;
            return f > 0 ? Math.Max(0, f - TotalBytes) : -1;
        }

        private long Half(long size) { return Math.Max(MinSize, size / 2); }

        private void WaitForDialogs()
        {
            bool told = false;
            while (!stop && phone.CopyDialogOpen())
            {
                if (!told) { Log("Windowsのコピー画面が閉じるのを待っています。"); told = true; }
                Pause(PollMs);
            }
        }

        // コピー画面が出ている間と、コピー元が使われている間は「進行中」。
        // その後、同じ大きさのファイルが機器側に見えれば成功、動きが止まったままなら失敗。
        private bool WaitCopy(string name, string link, long expected)
        {
            Pause(2 * PollMs);
            DateTime? idle = null;
            int ok = 0;
            long previous = -2;
            while (true)
            {
                if (phone.CopyDialogOpen() || InUse(link))
                {
                    idle = null;
                    ok = 0;
                }
                else
                {
                    long now = phone.SizeOf(name);
                    if (now == expected)
                    {
                        if (++ok >= 2) return true;
                    }
                    else
                    {
                        ok = 0;
                        if (now > previous) idle = null;
                        else if (idle == null) idle = DateTime.UtcNow;
                        else if ((DateTime.UtcNow - idle.Value).TotalSeconds >= IdleSeconds) return false;
                    }
                    previous = now;
                }
                Pause(PollMs);
            }
        }

        private static bool InUse(string path)
        {
            try
            {
                using (new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.None)) { }
                return false;
            }
            catch (IOException) { return true; }
        }

        private void CreateDummy(string path, long bytes)
        {
            long free = new DriveInfo(Path.GetPathRoot(Path.GetFullPath(path))).AvailableFreeSpace;
            if (free < bytes + PcReserve)
                throw new IOException(string.Format("PCの空き容量が足りません（約 {0:N1} GB 必要）。", (double)(bytes + PcReserve) / GB));

            byte[] buffer = new byte[4 * MB];
            Random rnd = new Random();
            using (FileStream fs = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.None, 1 << 20))
            {
                long left = bytes;
                while (left > 0)
                {
                    if (stop) throw new OperationCanceledException();
                    int size = (int)Math.Min(buffer.Length, left);
                    if (random) rnd.NextBytes(buffer);
                    fs.Write(buffer, 0, size);
                    left -= size;
                }
            }
        }

        private static void TryDelete(string path)
        {
            try { File.Delete(path); } catch { }
        }

        private void CleanUp(string runDir)
        {
            if (runDir == null || !Directory.Exists(runDir)) return;
            Status = "PCの一時ファイルを削除しています";
            for (int i = 0; i < 20; i++)
            {
                try
                {
                    Directory.Delete(runDir, true);
                    Log("PCの一時ファイルを削除しました。");
                    return;
                }
                catch { Pause(2 * PollMs); }
            }
            Log("PCの一時ファイルを削除できませんでした。手で消してください: {0}", runDir);
        }
    }
}
