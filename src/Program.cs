// Copyright (c) 2026 wolfloat
// SPDX-License-Identifier: GPL-3.0-or-later

using System;
using System.Reflection;
using System.Windows.Forms;

[assembly: AssemblyTitle("MTP FullFill - ダミーデータ書き込み")]
[assembly: AssemblyProduct("MTP FullFill")]
[assembly: AssemblyCopyright("Copyright (c) 2026 wolfloat (GPL-3.0-or-later)")]
[assembly: AssemblyVersion("1.0.0.0")]
[assembly: AssemblyFileVersion("1.0.0.0")]

namespace MtpFullFill
{
    internal static class Program
    {
        [STAThread]
        private static void Main()
        {
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            Application.Run(new MainForm());
        }
    }
}
