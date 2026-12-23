// Copyright (c) 2026 wolfloat
// SPDX-License-Identifier: GPL-3.0-or-later

using System;
using System.Collections.Generic;
using System.Drawing;
using System.IO;
using System.Threading;
using System.Windows.Forms;

namespace MtpFullFill
{
    public sealed class MainForm : Form
    {
        public const string Title = "MTP FullFill - ダミーデータ書き込み";
        private const string NextSteps =
            "次にやること:\r\n" +
            "1. 機器の中の「dummy_」で始まるファイルを、全部消す\r\n" +
            "2. 機器の設定から、もう一度「すべてのデータを消去」で初期化する";

        private readonly ComboBox phones = new ComboBox();
        private readonly ComboBox storages = new ComboBox();
        private readonly ComboBox content = new ComboBox();
        private readonly NumericUpDown size = new NumericUpDown();
        private readonly TextBox work = new TextBox();
        private readonly TextBox log = new TextBox();
        private readonly Button refresh = new Button();
        private readonly Button browse = new Button();
        private readonly Button start = new Button();
        private readonly Button stop = new Button();
        private readonly Label free = new Label();
        private readonly Label status = new Label();
        private readonly Label stats = new Label();
        private readonly ProgressBar bar = new ProgressBar();
        private readonly System.Windows.Forms.Timer timer = new System.Windows.Forms.Timer();

        private FillWorker worker;
        private DateTime startedAt;
        private bool closeWhenDone;

        public MainForm()
        {
            SuspendLayout();
            AutoScaleDimensions = new SizeF(96F, 96F);
            AutoScaleMode = AutoScaleMode.Dpi;
            Text = Title;
            Font = new Font("Yu Gothic UI", 9F);
            StartPosition = FormStartPosition.CenterScreen;
            ClientSize = new Size(640, 620);
            MinimumSize = new Size(656, 560);
            try { Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath); } catch { }

            Caption("機器", 16, 18);
            Place(phones, 130, 14, 400, 24);
            Place(refresh, 540, 13, 84, 28);
            refresh.Text = "更新";
            Caption("保存先", 16, 54);
            Place(storages, 130, 50, 400, 24);
            Place(free, 130, 80, 400, 20);
            free.ForeColor = SystemColors.GrayText;

            Caption("ファイルの大きさ", 16, 112);
            size.Minimum = 1;
            size.Maximum = 32;
            size.Value = 4;
            Place(size, 130, 108, 70, 24);
            Caption("GB", 206, 112);
            Caption("中身", 262, 112);
            Place(content, 300, 108, 180, 24);
            content.Items.AddRange(new object[] { "ランダム", "すべてゼロ（作成が速い）" });
            content.SelectedIndex = 0;

            Caption("作業フォルダ", 16, 148);
            Place(work, 130, 144, 400, 24);
            work.Text = Path.GetTempPath().TrimEnd('\\');
            Place(browse, 540, 143, 84, 28);
            browse.Text = "参照...";
            Caption("PCの空きは、ダミーファイル1個ぶんだけ使います。終わると自動で消します。", 130, 180).ForeColor = SystemColors.GrayText;

            Place(start, 16, 212, 130, 38);
            start.Text = "開始";
            Place(stop, 156, 212, 260, 38);
            stop.Text = "停止（今のファイルが終わったら）";
            stop.Enabled = false;

            Place(bar, 16, 264, 608, 20);
            bar.Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right;
            Place(status, 16, 292, 608, 20);
            status.Text = "状態: 待機中";
            Place(stats, 16, 314, 608, 20);
            stats.Text = "書き込み済み: 0.0 GB（0 個）";

            log.Multiline = true;
            log.ReadOnly = true;
            log.ScrollBars = ScrollBars.Vertical;
            log.BackColor = SystemColors.Window;
            log.Font = new Font("MS Gothic", 9F);
            Place(log, 16, 342, 608, 262);
            log.Anchor = AnchorStyles.Top | AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right;

            phones.DropDownStyle = storages.DropDownStyle = content.DropDownStyle = ComboBoxStyle.DropDownList;
            ResumeLayout(false);
            PerformLayout();

            refresh.Click += delegate { LoadPhones(); };
            phones.SelectedIndexChanged += delegate { LoadStorages(); };
            storages.SelectedIndexChanged += delegate { ShowFree(); };
            browse.Click += delegate { Browse(); };
            start.Click += delegate { Start(); };
            stop.Click += delegate { StopRequested(); };
            timer.Interval = 500;
            timer.Tick += delegate { Tick(); };
        }

        private Label Caption(string text, int x, int y)
        {
            Label l = new Label();
            l.Text = text;
            l.AutoSize = true;
            l.Location = new Point(x, y);
            Controls.Add(l);
            return l;
        }

        private void Place(Control c, int x, int y, int w, int h)
        {
            c.Location = new Point(x, y);
            c.Size = new Size(w, h);
            Controls.Add(c);
        }

        protected override void OnShown(EventArgs e)
        {
            base.OnShown(e);
            Log("1. 機器をUSBでつなぎ、ロックを解除して、USBを「ファイル転送」にする");
            Log("2. 機器と保存先を選んで「開始」を押す");
            LoadPhones();
        }

        private void Log(string text)
        {
            log.AppendText("[" + DateTime.Now.ToString("HH:mm:ss") + "] " + text + "\r\n");
        }

        private void LoadPhones()
        {
            phones.Items.Clear();
            storages.Items.Clear();
            free.Text = "";
            try { phones.Items.AddRange(ShellPhone.ListPhones().ToArray()); }
            catch (Exception ex) { Log("機器の一覧を取得できませんでした: " + ex.Message); return; }
            if (phones.Items.Count > 0) phones.SelectedIndex = 0;
            else Log("機器が見つかりません。USBでつないで、ロックを解除し、「ファイル転送」にしてから「更新」を押してください。");
        }

        private void LoadStorages()
        {
            storages.Items.Clear();
            free.Text = "";
            PhoneInfo p = phones.SelectedItem as PhoneInfo;
            if (p == null) return;
            try { storages.Items.AddRange(ShellPhone.ListStorages(p.Path).ToArray()); }
            catch (Exception ex) { Log("保存先の一覧を取得できませんでした: " + ex.Message); return; }
            if (storages.Items.Count > 0) storages.SelectedIndex = 0;
            else Log("機器の中身が見えません。ロックを解除し、USBを「ファイル転送」にして、「更新」を押してください。");
        }

        private void ShowFree()
        {
            StorageInfo s = storages.SelectedItem as StorageInfo;
            free.Text = s == null || s.Free < 0 ? ""
                : string.Format("空き {0:N1} GB", (double)s.Free / FillWorker.GB)
                  + (s.Capacity > 0 ? string.Format(" / 全体 {0:N1} GB", (double)s.Capacity / FillWorker.GB) : "");
        }

        private void Browse()
        {
            using (FolderBrowserDialog d = new FolderBrowserDialog())
            {
                d.Description = "作業フォルダを選んでください（この中に一時ファイルを作ります）";
                if (d.ShowDialog(this) == DialogResult.OK) work.Text = d.SelectedPath;
            }
        }

        private void Warn(string text)
        {
            MessageBox.Show(this, text, Title, MessageBoxButtons.OK, MessageBoxIcon.Warning);
        }

        private bool WorkFolderOk(string folder, long bytes)
        {
            try
            {
                if (!Directory.Exists(folder)) { Warn("作業フォルダが見つかりません。"); return false; }
                DriveInfo d = new DriveInfo(Path.GetPathRoot(Path.GetFullPath(folder)));
                if (d.DriveFormat != "NTFS")
                {
                    Warn("作業フォルダは、NTFSのドライブにしてください（ハードリンクを使うため）。");
                    return false;
                }
                long need = bytes + 300 * FillWorker.MB;
                if (d.AvailableFreeSpace < need)
                {
                    Warn(string.Format("作業フォルダのドライブの空きが足りません。約 {0:N1} GB 必要です。", (double)need / FillWorker.GB));
                    return false;
                }
                return true;
            }
            catch
            {
                Warn("この作業フォルダは使えません。PC内のドライブ（C: など）を指定してください。");
                return false;
            }
        }

        private void Start()
        {
            PhoneInfo p = phones.SelectedItem as PhoneInfo;
            StorageInfo s = storages.SelectedItem as StorageInfo;
            if (p == null || s == null) { Warn("機器と保存先を選んでください。"); return; }
            string folder = work.Text.Trim();
            long bytes = (long)size.Value * FillWorker.GB;
            if (!WorkFolderOk(folder, bytes)) return;

            string ask = string.Format(
                "機器「{0}」の「{1}」を、ダミーファイルで満タンにします。\r\n" +
                "機器の既存データは消しません（ファイルを追加するだけです）。\r\n" +
                "数十分から数時間かかります。PCのスリープは自動で止めます。\r\n\r\n" +
                "機器は充電しながら、スリープやロックがかからないようにしておいてください。\r\n\r\n開始しますか？", p.Name, s.Name);
            if (MessageBox.Show(this, ask, Title, MessageBoxButtons.YesNo, MessageBoxIcon.Question) != DialogResult.Yes) return;

            Log(string.Format("開始します: {0} / {1} / {2} GB", p.Name, s.Name, size.Value));
            Launch(new FillWorker(new ShellPhone(p.Path, s.Name), folder, bytes, content.SelectedIndex == 0));
        }

        private void Launch(FillWorker w)
        {
            worker = w;
            startedAt = DateTime.UtcNow;
            SetIdle(false);
            Thread t = new Thread(w.Run);
            t.SetApartmentState(ApartmentState.STA);
            t.IsBackground = true;
            t.Start();
            timer.Start();
        }

        private void SetIdle(bool idle)
        {
            foreach (Control c in new Control[] { phones, refresh, storages, size, content, work, browse, start }) c.Enabled = idle;
            stop.Enabled = !idle;
        }

        private void StopRequested()
        {
            if (worker == null) return;
            worker.RequestStop();
            stop.Enabled = false;
            Log("停止を受け付けました。今のコピーが終わったら止めます。すぐ止めたいときは、Windowsのコピー画面で「キャンセル」を押してください。");
        }

        private void Tick()
        {
            if (worker == null) return;
            bool finished = worker.Done; // 先に見ておくと、最後のログを取りこぼさない
            foreach (string line in worker.TakeLog()) log.AppendText(line + "\r\n");

            TimeSpan t = DateTime.UtcNow - startedAt;
            long total = worker.TotalBytes;
            status.Text = "状態: " + worker.Status;
            stats.Text = string.Format("書き込み済み: {0:N1} GB（{1} 個）　平均 {2:N0} MB/秒　経過 {3:D2}:{4:D2}:{5:D2}",
                (double)total / FillWorker.GB, worker.Count, (double)total / FillWorker.MB / Math.Max(1, t.TotalSeconds),
                (int)t.TotalHours, t.Minutes, t.Seconds);
            if (worker.InitialFree > 0)
            {
                bar.Style = ProgressBarStyle.Continuous;
                bar.Value = (int)Math.Min(100, 100.0 * total / worker.InitialFree);
            }
            else bar.Style = ProgressBarStyle.Marquee;

            if (finished) Finish();
        }

        private void Finish()
        {
            timer.Stop();
            FillWorker w = worker;
            worker = null;
            SetIdle(true);
            bar.Style = ProgressBarStyle.Continuous;
            status.Text = "状態: 終了";
            string amount = string.Format("{0:N1} GB（{1} 個）", (double)w.TotalBytes / FillWorker.GB, w.Count);

            if (closeWhenDone) { Close(); return; }
            if (w.Result == FillResult.Error)
            {
                Warn("途中で止まりました。書き込み済み: " + amount + "\r\n\r\n" + w.Message);
                return;
            }
            string head = w.Result == FillResult.Full ? "満タンになりました。" : "停止しました。";
            Log(head + "合計 " + amount);
            MessageBox.Show(this, head + "合計 " + amount + " を書き込みました。\r\n\r\n" + NextSteps, Title, MessageBoxButtons.OK, MessageBoxIcon.Information);
        }

        protected override void OnFormClosing(FormClosingEventArgs e)
        {
            if (worker != null && e.CloseReason == CloseReason.UserClosing)
            {
                e.Cancel = true;
                if (!closeWhenDone && MessageBox.Show(this, "実行中です。止めてから閉じますか？（PCの一時ファイルは自動で消します）", Title,
                        MessageBoxButtons.YesNo, MessageBoxIcon.Question) == DialogResult.Yes)
                {
                    closeWhenDone = true;
                    StopRequested();
                    if (worker == null) e.Cancel = false; // 質問の間に終わっていた
                }
            }
            base.OnFormClosing(e);
        }
    }
}
