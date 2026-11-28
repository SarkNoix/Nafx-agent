using System;
using System.Diagnostics;
using System.IO;
using System.Net.Sockets;
using System.Threading;
using System.Windows.Forms;

// Nafx.exe —— 桌面总开关。
// 只做三件事：查面板在不在 → 不在就用 launcher.ps1 拉起来 → 等待就绪后开面板。
// 为什么要这个 exe：.bat 双击会闪一个黑框，而且用户分不清「该跑哪个脚本」。
static class Nafx
{
    const int PANEL_PORT = 8090;
    const string PANEL_URL = "http://127.0.0.1:8090/";

    static string Root
    {
        get { return Path.GetDirectoryName(Application.ExecutablePath); }
    }

    static bool PortUp(int port)
    {
        try
        {
            using (var c = new TcpClient())
            {
                IAsyncResult ar = c.BeginConnect("127.0.0.1", port, null, null);
                if (!ar.AsyncWaitHandle.WaitOne(1500)) return false;
                c.EndConnect(ar);
                return true;
            }
        }
        catch { return false; }
    }

    // 优先 pwsh 7（工程里不少脚本按 7 写的），找不到退回系统自带的 5.1
    static string FindShell()
    {
        string pathEnv = Environment.GetEnvironmentVariable("PATH") ?? "";
        foreach (string raw in pathEnv.Split(';'))
        {
            string dir = raw.Trim().Trim('"');
            if (dir.Length == 0) continue;
            try
            {
                string f = Path.Combine(dir, "pwsh.exe");
                if (File.Exists(f)) return f;
            }
            catch { }
        }
        string ps5 = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
        return File.Exists(ps5) ? ps5 : "powershell.exe";
    }

    static void LaunchScript(string script, string extraArgs, bool wait)
    {
        var psi = new ProcessStartInfo(FindShell(), "-NoProfile -ExecutionPolicy Bypass -File \"" + script + "\"" + extraArgs);
        psi.WorkingDirectory = Root;
        psi.UseShellExecute = false;
        psi.CreateNoWindow = true;
        psi.WindowStyle = ProcessWindowStyle.Hidden;
        using (var p = Process.Start(psi))
        {
            if (wait) p.WaitForExit(180000);
        }
    }

    static void OpenPanel()
    {
        string[] browsers = new string[] {
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), @"Google\Chrome\Application\chrome.exe"),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86), @"Microsoft\Edge\Application\msedge.exe"),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), @"Microsoft\Edge\Application\msedge.exe")
        };
        foreach (string b in browsers)
        {
            try
            {
                if (File.Exists(b))
                {
                    Process.Start(new ProcessStartInfo(b, "--app=" + PANEL_URL) { UseShellExecute = false });
                    return;
                }
            }
            catch { }
        }
        try { Process.Start(PANEL_URL); } catch { }
    }

    static void StartNafx(bool quiet)
    {
        if (PortUp(PANEL_PORT))
        {
            OpenPanel();
            if (!quiet) Info("Nafx 已经在跑了，面板给你打开了。");
            return;
        }

        string launcher = Path.Combine(Root, "launcher.ps1");
        if (!File.Exists(launcher))
        {
            Err("找不到 launcher.ps1，这个 exe 得跟其他文件放在一起。\n当前目录：" + Root);
            return;
        }

        LaunchScript(launcher, " -NoBrowser", false);

        for (int i = 0; i < 150; i++)
        {
            if (PortUp(PANEL_PORT))
            {
                Thread.Sleep(400);
                OpenPanel();
                if (!quiet) Info("Nafx 已启动，面板已打开。\n\n想关掉就双击「Nafx 停止」或再运行一次这个 exe 选停止。");
                return;
            }
            Thread.Sleep(1000);
        }

        Err("等了 150 秒面板还没起来。\n\n先看日志：logs\\panel.log\n也可以手动跑 Nafx.bat 看具体报错。");
    }

    static void StopNafx(bool quiet)
    {
        string stop = Path.Combine(Root, "stop.ps1");
        if (File.Exists(stop) && File.Exists(Path.Combine(Root, "scripts", "gateway.ps1")))
        {
            var psi = new ProcessStartInfo(FindShell(), "-NoProfile -ExecutionPolicy Bypass -File \"" + stop + "\"");
            psi.WorkingDirectory = Root;
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.WindowStyle = ProcessWindowStyle.Hidden;
            try { using (var p = Process.Start(psi)) { p.WaitForExit(20000); } } catch { }
        }
        LaunchScript(Path.Combine(Root, "scripts", "gateway.ps1"), " -Stop", true);
        if (!quiet) Info("已经停了。模型服务、面板、网关都关了。");
    }

    static void Info(string text)
    {
        MessageBox.Show(text, "Nafx", MessageBoxButtons.OK, MessageBoxIcon.Information);
    }

    static void Err(string text)
    {
        MessageBox.Show(text, "Nafx · 启动失败", MessageBoxButtons.OK, MessageBoxIcon.Warning);
    }

    [STAThread]
    static void Main(string[] args)
    {
        Application.EnableVisualStyles();
        bool stop = false, quiet = false;
        foreach (string a in args)
        {
            if (a.Equals("-stop", StringComparison.OrdinalIgnoreCase) || a.Equals("--stop", StringComparison.OrdinalIgnoreCase)) stop = true;
            if (a.Equals("--quiet", StringComparison.OrdinalIgnoreCase)) quiet = true;
        }
        try
        {
            if (stop) StopNafx(quiet);
            else StartNafx(quiet);
        }
        catch (Exception e)
        {
            Err("出错了：" + e.Message);
        }
    }
}
