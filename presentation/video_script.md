# MicroBox video script (about 4.5–5 minutes, 11 slides)

Speak a little fast and don't stop. The times are a guide.

## 1. Title (0:00–0:15)
Assalamu Alaikum. I am Abu Bakkar Siddik, ID 231002015. My OS Lab project is MicroBox, a lightweight Linux container sandbox. It runs any program in an isolated box and limits its memory, CPU and processes.

## 2. Why MicroBox? (0:15–0:40)
An unknown program can read all our files, a memory leak can freeze the PC, and a fork bomb can crash the system. MicroBox runs the program inside an isolated box with fixed limits. Online judges like Codeforces and Docker containers use the same idea.

## 3. How it works (0:40–1:10)
It works in five steps: create a cgroup with the limits, create new namespaces with unshare, change the root folder with chroot, run the command as PID 1, and finally read the statistics, print a report and clean up.

## 4. Code: limits, stop and report (1:10–1:45)
This is the most important code. On the left, MicroBox creates a cgroup folder and writes the limits into kernel files: memory.max for RAM, cpu.max for the CPU quota every 100 milliseconds, and pids.max for the number of processes. On the right, writing 1 to cgroup.kill makes the kernel kill every process in the box, and the report reads memory.events and cpu.stat.

## 5. Code: creating the box (1:45–2:15)
Here the process joins the cgroup, so all its children are limited too. unshare creates new PID, mount, hostname, IPC and network namespaces. chroot changes the root folder. Inside, it mounts its own proc, sets its own hostname, and runs the command as PID 1.

## 6. OS concepts used (2:15–2:40)
PID namespace is process management. Mount namespace and chroot are file systems. The memory limit is memory management with the OOM killer. The CPU limit is CPU scheduling. The process limit makes fork fail. The other namespaces give protection.

## 7. Test results (2:40–3:05)
A program that tried to use 200 MB was killed at exactly 50 MB. A 5-second busy loop at 20% CPU used only 1.01 seconds of CPU. A fork bomb was blocked at 20 processes, and sleep 100 was killed after 3 seconds.

## 8. Screenshots: terminal (3:05–3:20)
Inside the box, ps shows only two processes and the hostname is the box's own. top shows the box using 19.9% CPU with a 20% limit.

## 9. Screenshots: web dashboard (3:20–3:35)
I also made a web dashboard. The core is still the shell script; Python only shows the page with live RAM and CPU bars and a Stop button.

## 10. Progress (3:35–3:50)
About 85 percent is implemented and the code is on GitHub. Next: a virtual network, a separate file system per box, and the final report.

## 11. Live demo (3:50–4:50)
- Terminal: `sudo ./scripts/demo.sh`
- Show step 1 (isolation) and step 2 (memory limit). Step 3 (CPU) only if time is left.
- End: "Thank you."
