using System;
using System.IO;
using System.IO.Compression;
using System.Reflection;
using System.Text;

// Nafx-Setup.exe —— 自解压安装器。
//
// 结构：本 exe = [安装器本体][zip 负载][8 字节 zip 长度]
// 启动时读最后 8 字节拿到 zip 长度，算出起点，把负载整段拷到临时文件再解压。
// 为什么不做成 .NET 内嵌资源：csc 塞 60 MB 资源会遇到限制，
// 追加在尾部最省事，也不影响 exe 自身被双击运行（Windows 只按 PE 头加载）。
static class Setup
{
    const int TRAILER = 8;
    const string DEFAULT_DIR = @"E:\Nafx";

    static void Main(string[] args)
    {
        Console.OutputEncoding = Encoding.UTF8;
        string dir = null;
        bool silent = false, noShortcut = false, launch = false;
        foreach (string a in args)
        {
            if (a.StartsWith("--dir=", StringComparison.OrdinalIgnoreCase)) dir = a.Substring(6).Trim('"');
            else if (a.Equals("--silent", StringComparison.OrdinalIgnoreCase)) silent = true;
            else if (a.Equals("--no-shortcut", StringComparison.OrdinalIgnoreCase)) noShortcut = true;
            else if (a.Equals("--launch", StringComparison.OrdinalIgnoreCase)) launch = true;
        }
        if (string.IsNullOrWhiteSpace(dir)) dir = DEFAULT_DIR;
        dir = Path.GetFullPath(dir);

        try
        {
            Console.WriteLine("Nafx 安装器");
            Console.WriteLine("装到：" + dir);
            Console.WriteLine();

            bool existed = File.Exists(Path.Combine(dir, "config.json"));
            if (existed) Console.WriteLine("检测到已有安装：只更新程序文件，models / logs / workspace / api-key.json 不动。");
            Console.WriteLine();

            Directory.CreateDirectory(dir);

            string payloadZip = ExtractPayloadToTemp();
            int files = Unpack(payloadZip, dir, silent);
            try { File.Delete(payloadZip); } catch { }

            Console.WriteLine();
            Console.WriteLine("解压完成：" + files + " 个文件。");

            if (!noShortcut) CreateShortcuts(dir, silent);

            // 让 exe 自己知道装在哪：快捷方式已经指对了，这里只是留个记录
            try
            {
                File.WriteAllText(Path.Combine(dir, "install.txt"),
                    "安装时间：" + DateTime.Now.ToString("yyyy-MM-dd HH:mm") + "\r\n安装目录：" + dir + "\r\n",
                    new UTF8Encoding(false));
            }
            catch { }

            Console.WriteLine();
            Console.WriteLine("装好了：双击「Nafx」启动（会自动要管理员权限）；");
            Console.WriteLine("停止：双击「Nafx 停止」，或者在命令行跑 Nafx.exe -stop");
            Console.WriteLine("接口模式记得放 api-key.json，本地模式记得往 models\\ 里放 gguf。");

            if (launch)
            {
                string nafxExe = Path.Combine(dir, "Nafx.exe");
                if (File.Exists(nafxExe)) Process2.Start(nafxExe, "");
            }
            else if (!silent)
            {
                Console.WriteLine();
                Console.Write("现在启动 Nafx？(Y/n) ");
                string s = Console.ReadLine();
                if (s == null || s.Trim().Length == 0 || s.Trim().StartsWith("y", StringComparison.OrdinalIgnoreCase))
                {
                    string nafxExe = Path.Combine(dir, "Nafx.exe");
                    if (File.Exists(nafxExe)) Process2.Start(nafxExe, "");
                }
            }

            if (!silent)
            {
                Console.WriteLine();
                Console.WriteLine("按回车关闭。");
                Console.ReadLine();
            }
        }
        catch (Exception e)
        {
            Console.WriteLine("安装失败：" + e.Message);
            Console.WriteLine(e.StackTrace);
            if (!silent) { Console.WriteLine("按回车关闭。"); Console.ReadLine(); }
        }
    }

    static string ExtractPayloadToTemp()
    {
        string self = Assembly.GetExecutingAssembly().Location;
        if (string.IsNullOrEmpty(self)) self = Environment.GetCommandLineArgs()[0];
        long total = new FileInfo(self).Length;

        long zipLen;
        using (var fs = new FileStream(self, FileMode.Open, FileAccess.Read))
        {
            fs.Seek(-TRAILER, SeekOrigin.End);
            byte[] b = new byte[TRAILER];
            fs.Read(b, 0, TRAILER);
            zipLen = BitConverter.ToInt64(b, 0);
            if (zipLen <= 0 || zipLen > total - TRAILER)
                throw new InvalidOperationException("安装包损坏（负载长度不合法：" + zipLen + "）");
        }

        long offset = total - TRAILER - zipLen;
        string tmp = Path.Combine(Path.GetTempPath(), "nafx_payload_" + Guid.NewGuid().ToString("N").Substring(0, 8) + ".zip");

        using (var src = new FileStream(self, FileMode.Open, FileAccess.Read))
        using (var dst = new FileStream(tmp, FileMode.Create, FileAccess.Write))
        {
            src.Seek(offset, SeekOrigin.Begin);
            byte[] buf = new byte[1024 * 256];
            long left = zipLen;
            while (left > 0)
            {
                int want = (int)Math.Min(buf.Length, left);
                int got = src.Read(buf, 0, want);
                if (got <= 0) break;
                dst.Write(buf, 0, got);
                left -= got;
            }
        }
        return tmp;
    }

    static int Unpack(string zipPath, string target, bool silent)
    {
        int count = 0;
        using (var zip = ZipFile.OpenRead(zipPath))
        {
            foreach (ZipArchiveEntry e in zip.Entries)
            {
                string full = Path.GetFullPath(Path.Combine(target, e.FullName));
                // 防目录穿越：只允许落在安装目录里
                if (!full.StartsWith(Path.GetFullPath(target).TrimEnd('\\') + "\\", StringComparison.OrdinalIgnoreCase)
                    && !string.Equals(full, Path.GetFullPath(target), StringComparison.OrdinalIgnoreCase))
                    continue;

                if (e.FullName.EndsWith("/") || e.FullName.EndsWith("\\"))
                {
                    Directory.CreateDirectory(full);
                    continue;
                }

                Directory.CreateDirectory(Path.GetDirectoryName(full));
                e.ExtractToFile(full, true);
                count++;
                if (!silent && count % 100 == 0) Console.WriteLine("  已解压 " + count + " 个文件…");
            }
        }
        return count;
    }

    static void CreateShortcuts(string dir, bool silent)
    {
        string exe = Path.Combine(dir, "Nafx.exe");
        if (!File.Exists(exe)) return;
        try
        {
            string desktop = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
            string programs = Environment.GetFolderPath(Environment.SpecialFolder.Programs);
            Directory.CreateDirectory(programs);

            MakeLink(Path.Combine(desktop, "Nafx.lnk"), exe, "", dir, exe);
            MakeLink(Path.Combine(programs, "Nafx.lnk"), exe, "", dir, exe);
            MakeLink(Path.Combine(desktop, "Nafx 停止.lnk"), exe, "-stop", dir, exe);
            if (!silent) Console.WriteLine("快捷方式：桌面「Nafx」「Nafx 停止」+ 开始菜单「Nafx」");
        }
        catch (Exception e)
        {
            Console.WriteLine("建快捷方式失败（不影响使用）：" + e.Message);
        }
    }

    // WScript.Shell 走后期绑定，省掉对 Interop 程序集的编译期引用
    static void MakeLink(string linkPath, string target, string arguments, string workDir, string icon)
    {
        Type shellType = Type.GetTypeFromProgID("WScript.Shell");
        object shell = Activator.CreateInstance(shellType);
        object link = shellType.InvokeMember("CreateShortcut", BindingFlags.InvokeMethod, null, shell, new object[] { linkPath });
        Type linkType = link.GetType();
        linkType.InvokeMember("TargetPath", BindingFlags.SetProperty, null, link, new object[] { target });
        linkType.InvokeMember("Arguments", BindingFlags.SetProperty, null, link, new object[] { arguments });
        linkType.InvokeMember("WorkingDirectory", BindingFlags.SetProperty, null, link, new object[] { workDir });
        linkType.InvokeMember("IconLocation", BindingFlags.SetProperty, null, link, new object[] { icon + ",0" });
        linkType.InvokeMember("Save", BindingFlags.InvokeMethod, null, link, null);
    }
}

static class Process2
{
    public static void Start(string file, string args)
    {
        try
        {
            var psi = new System.Diagnostics.ProcessStartInfo(file, args);
            psi.UseShellExecute = true;
            System.Diagnostics.Process.Start(psi);
        }
        catch { }
    }
}
