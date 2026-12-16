using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

internal static class CodexHiddenProcessHost
{
    private const int JobObjectExtendedLimitInformationClass = 9;
    private const uint JobObjectLimitKillOnJobClose = 0x00002000;

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateJobObject(IntPtr jobAttributes, string name);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetInformationJobObject(
        IntPtr job,
        int informationClass,
        IntPtr information,
        uint informationLength);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr handle);

    [StructLayout(LayoutKind.Sequential)]
    private struct JobObjectBasicLimitInformation
    {
        public long PerProcessUserTimeLimit;
        public long PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize;
        public UIntPtr MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass;
        public uint SchedulingClass;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct IoCounters
    {
        public ulong ReadOperationCount;
        public ulong WriteOperationCount;
        public ulong OtherOperationCount;
        public ulong ReadTransferCount;
        public ulong WriteTransferCount;
        public ulong OtherTransferCount;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct JobObjectExtendedLimitInformation
    {
        public JobObjectBasicLimitInformation BasicLimitInformation;
        public IoCounters IoInfo;
        public UIntPtr ProcessMemoryLimit;
        public UIntPtr JobMemoryLimit;
        public UIntPtr PeakProcessMemoryUsed;
        public UIntPtr PeakJobMemoryUsed;
    }

    public static int Main(string[] args)
    {
        string executable = null;
        var childArguments = new List<string>();
        for (var index = 0; index < args.Length; index++)
        {
            if (args[index] == "--exe" && index + 1 < args.Length)
            {
                executable = args[++index];
            }
            else if (args[index] == "--arg" && index + 1 < args.Length)
            {
                childArguments.Add(args[++index]);
            }
            else
            {
                return WriteFailure("Unexpected hidden-host argument: " + args[index]);
            }
        }

        if (String.IsNullOrWhiteSpace(executable))
        {
            return WriteFailure("Missing --exe for the hidden child process.");
        }

        var logDirectory = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "CodexAppServer",
            "logs");
        Directory.CreateDirectory(logDirectory);
        var stdoutWriter = OpenLogWriter(Path.Combine(logDirectory, "hidden-host.stdout.log"));
        var stderrWriter = OpenLogWriter(Path.Combine(logDirectory, "hidden-host.stderr.log"));
        var job = CreateJobObject(IntPtr.Zero, null);
        if (job == IntPtr.Zero)
        {
            return WriteFailure("CreateJobObject failed: " + Marshal.GetLastWin32Error());
        }

        try
        {
            var information = new JobObjectExtendedLimitInformation();
            information.BasicLimitInformation.LimitFlags = JobObjectLimitKillOnJobClose;
            var informationSize = Marshal.SizeOf(typeof(JobObjectExtendedLimitInformation));
            var informationPointer = Marshal.AllocHGlobal(informationSize);
            try
            {
                Marshal.StructureToPtr(information, informationPointer, false);
                if (!SetInformationJobObject(
                    job,
                    JobObjectExtendedLimitInformationClass,
                    informationPointer,
                    (uint)informationSize))
                {
                    return WriteFailure(
                        "SetInformationJobObject failed: " + Marshal.GetLastWin32Error());
                }
            }
            finally
            {
                Marshal.FreeHGlobal(informationPointer);
            }

            var startInfo = new ProcessStartInfo
            {
                FileName = executable,
                Arguments = JoinArguments(childArguments),
                WorkingDirectory = Directory.GetCurrentDirectory(),
                UseShellExecute = false,
                CreateNoWindow = true,
                WindowStyle = ProcessWindowStyle.Hidden,
                RedirectStandardOutput = true,
                RedirectStandardError = true
            };
            using (var process = new Process())
            {
                process.StartInfo = startInfo;
                process.OutputDataReceived += delegate(object sender, DataReceivedEventArgs eventArgs)
                {
                    if (eventArgs.Data != null)
                    {
                        lock (stdoutWriter)
                        {
                            stdoutWriter.WriteLine(eventArgs.Data);
                        }
                    }
                };
                process.ErrorDataReceived += delegate(object sender, DataReceivedEventArgs eventArgs)
                {
                    if (eventArgs.Data != null)
                    {
                        lock (stderrWriter)
                        {
                            stderrWriter.WriteLine(eventArgs.Data);
                        }
                    }
                };

                if (!process.Start())
                {
                    return WriteFailure("The hidden child process did not start.");
                }
                if (!AssignProcessToJobObject(job, process.Handle))
                {
                    var error = Marshal.GetLastWin32Error();
                    try
                    {
                        process.Kill();
                    }
                    catch
                    {
                    }
                    return WriteFailure("AssignProcessToJobObject failed: " + error);
                }

                process.BeginOutputReadLine();
                process.BeginErrorReadLine();
                process.WaitForExit();
                process.WaitForExit();
                return process.ExitCode;
            }
        }
        finally
        {
            CloseHandle(job);
            stdoutWriter.Dispose();
            stderrWriter.Dispose();
        }
    }

    private static StreamWriter OpenLogWriter(string path)
    {
        var stream = new FileStream(
            path,
            FileMode.Append,
            FileAccess.Write,
            FileShare.ReadWrite);
        return new StreamWriter(stream, new UTF8Encoding(false))
        {
            AutoFlush = true
        };
    }

    private static string JoinArguments(IList<string> arguments)
    {
        var builder = new StringBuilder();
        for (var index = 0; index < arguments.Count; index++)
        {
            if (index > 0)
            {
                builder.Append(' ');
            }
            builder.Append(QuoteArgument(arguments[index]));
        }
        return builder.ToString();
    }

    private static string QuoteArgument(string argument)
    {
        var builder = new StringBuilder();
        builder.Append('"');
        var backslashes = 0;
        foreach (var character in argument)
        {
            if (character == '\\')
            {
                backslashes++;
                continue;
            }
            if (character == '"')
            {
                builder.Append('\\', backslashes * 2 + 1);
                builder.Append('"');
                backslashes = 0;
                continue;
            }
            builder.Append('\\', backslashes);
            builder.Append(character);
            backslashes = 0;
        }
        builder.Append('\\', backslashes * 2);
        builder.Append('"');
        return builder.ToString();
    }

    private static int WriteFailure(string message)
    {
        try
        {
            var logDirectory = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "CodexAppServer",
                "logs");
            Directory.CreateDirectory(logDirectory);
            File.AppendAllText(
                Path.Combine(logDirectory, "hidden-host.error.log"),
                DateTimeOffset.Now.ToString("o") + " " + message + Environment.NewLine,
                new UTF8Encoding(false));
        }
        catch
        {
        }
        return 2;
    }
}
