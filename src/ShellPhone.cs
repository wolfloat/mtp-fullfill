// Copyright (c) 2026 wolfloat
// SPDX-License-Identifier: GPL-3.0-or-later

using System;
using System.Collections;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

namespace MtpFullFill
{
    public sealed class PhoneInfo
    {
        public string Name;
        public string Path;
        public override string ToString() { return Name; }
    }

    public sealed class StorageInfo
    {
        public string Name;
        public long Free = -1;
        public long Capacity = -1;
        public override string ToString() { return Name; }
    }

    /// <summary>エクスプローラーと同じ仕組み（Shell.Application）で、MTPの機器に書き込む。</summary>
    public sealed class ShellPhone : IPhoneLink
    {
        private const int ThisPC = 17;      // ssfDRIVES
        private const int YesToAll = 16;    // FOF_NOCONFIRMATION

        private readonly string phonePath;
        private readonly string storageName;
        private dynamic storage;
        private dynamic folder;

        public ShellPhone(string phonePath, string storageName)
        {
            this.phonePath = phonePath;
            this.storageName = storageName;
        }

        private static IEnumerable Drives()
        {
            dynamic shell = Activator.CreateInstance(Type.GetTypeFromProgID("Shell.Application", true));
            return (IEnumerable)shell.NameSpace(ThisPC).Items();
        }

        private static dynamic Find(string path)
        {
            foreach (dynamic item in Drives())
                if ((string)item.Path == path) return item;
            return null;
        }

        private static long Number(dynamic item, string property)
        {
            try
            {
                object v = item.ExtendedProperty(property);
                return v == null ? -1 : Convert.ToInt64(v);
            }
            catch { return -1; }
        }

        public static List<PhoneInfo> ListPhones()
        {
            List<PhoneInfo> list = new List<PhoneInfo>();
            foreach (dynamic item in Drives())
            {
                try
                {
                    // ドライブ文字のあるものは除く（MTP機器だけを残す）
                    if ((bool)item.IsFolder && !(bool)item.IsFileSystem)
                        list.Add(new PhoneInfo { Name = (string)item.Name, Path = (string)item.Path });
                }
                catch { }
            }
            return list;
        }

        public static List<StorageInfo> ListStorages(string phonePath)
        {
            List<StorageInfo> list = new List<StorageInfo>();
            dynamic phone = Find(phonePath);
            if (phone == null) return list;
            foreach (dynamic s in (IEnumerable)phone.GetFolder.Items())
            {
                list.Add(new StorageInfo
                {
                    Name = (string)s.Name,
                    Free = Number(s, "System.FreeSpace"),
                    Capacity = Number(s, "System.Capacity")
                });
            }
            return list;
        }

        public void Connect()
        {
            dynamic phone = Find(phonePath);
            if (phone == null)
                throw new InvalidOperationException("機器が見つかりません。USBの接続と、機器のロック解除を確認してください。");
            foreach (dynamic s in (IEnumerable)phone.GetFolder.Items())
            {
                if ((string)s.Name != storageName) continue;
                storage = s;
                folder = s.GetFolder;
                return;
            }
            throw new InvalidOperationException("機器の保存先が見つかりません。ロックを解除して、USBを「ファイル転送」にしてください。");
        }

        public long FreeBytes() { return Number(storage, "System.FreeSpace"); }

        public void BeginCopy(string path) { folder.CopyHere(path, YesToAll); }

        public long SizeOf(string name)
        {
            try
            {
                dynamic item = folder.ParseName(name);
                if (item == null) return -1;
                long size = Number(item, "System.Size");
                return size >= 0 ? size : Convert.ToInt64((object)item.Size);
            }
            catch { return -1; }
        }

        public bool CopyDialogOpen()
        {
            bool found = false;
            EnumWindows(delegate(IntPtr h, IntPtr l)
            {
                StringBuilder sb = new StringBuilder(64);
                GetClassName(h, sb, sb.Capacity);
                if (sb.ToString() == "OperationStatusWindow" && IsWindowVisible(h)) found = true;
                return !found;
            }, IntPtr.Zero);
            return found;
        }

        public void HardLink(string link, string source)
        {
            if (!CreateHardLink(link, source, IntPtr.Zero)) throw new Win32Exception();
        }

        public void KeepAwake(bool on)
        {
            // ES_CONTINUOUS | ES_SYSTEM_REQUIRED
            SetThreadExecutionState(on ? 0x80000001u : 0x80000000u);
        }

        private delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);
        [DllImport("user32.dll")]
        private static extern bool EnumWindows(EnumProc proc, IntPtr lParam);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern int GetClassName(IntPtr hWnd, StringBuilder text, int max);
        [DllImport("user32.dll")]
        private static extern bool IsWindowVisible(IntPtr hWnd);
        [DllImport("kernel32.dll")]
        private static extern uint SetThreadExecutionState(uint flags);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool CreateHardLink(string link, string source, IntPtr security);
    }
}
