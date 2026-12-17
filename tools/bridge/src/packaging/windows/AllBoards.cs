// 「所有板子」页：登录后列出账号里的全部板子（管理员看到所有账号的），含手机号、IMEI、在线、线路、版本；双击看这块板的日志。
// 数据都来自主控，板子不用插在这台电脑上。日志在板子上就打过码：号码只留后 4 位，短信内容不进日志。
// 和 SimVoiceBridge.cs 一起编译，语法限制在 C# 5。
using System;
using System.Collections;
using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Windows.Forms;

namespace SimVoiceBridge
{
    /// 主控返回的一块板子。
    class CloudBoard
    {
        public int Id;
        public string Name = "", Number = "", Imei = "", Net = "", Version = "", Model = "", Owner = "", SipUser = "";
        public bool Online, Shared;
        public double LastSeen;
        public int? WifiRssi;

        static object Get(Dictionary<string, object> row, string key)
        {
            object value;
            return row.TryGetValue(key, out value) ? value : null;
        }

        public static string Text(Dictionary<string, object> row, string key)
        {
            object value = Get(row, key);
            return value == null ? "" : Convert.ToString(value, CultureInfo.InvariantCulture);
        }

        public static double Number64(Dictionary<string, object> row, string key)
        {
            object value = Get(row, key);
            return value == null ? 0 : Convert.ToDouble(value, CultureInfo.InvariantCulture);
        }

        static CloudBoard Parse(Dictionary<string, object> row, string numberKey)
        {
            var board = new CloudBoard
            {
                Id = (int)Number64(row, "id"), Name = Text(row, "name"), Number = Text(row, numberKey), Imei = Text(row, "imei"),
                Net = Text(row, "net"), Version = Text(row, "version"), Model = Text(row, "model"), Owner = Text(row, "owner_email"), SipUser = Text(row, "sip_endpoint"),
                Online = Get(row, "online") is bool && (bool)Get(row, "online"),
                Shared = Get(row, "shared") is bool && (bool)Get(row, "shared"), LastSeen = Number64(row, "last_seen")
            };
            if (Get(row, "wifi_rssi") != null) board.WifiRssi = (int)Number64(row, "wifi_rssi");
            return board;
        }

        public static IEnumerable<Dictionary<string, object>> Items(Dictionary<string, object> reply)
        {
            var items = reply == null ? null : Get(reply, "items") as IEnumerable;
            return items == null ? new Dictionary<string, object>[0] : items.OfType<Dictionary<string, object>>();
        }

        /// 自己的和共享给自己的；管理员再补上其他账号的。失败返回 null，error 是原因。
        public static List<CloudBoard> Load(out string error)
        {
            int status;
            var mine = ScriptSync.Api("GET", "/v1/devices", null, out status, out error);
            if (mine == null) return null;
            var boards = Items(mine).Select(row => Parse(row, "own")).ToList();
            string ignored;
            // 不是管理员会回 403，只显示自己的。
            var all = ScriptSync.Api("GET", "/v1/admin/devices", null, out status, out ignored);
            if (all == null)
            {
                if (status != 403) error = ignored;   // 没拿全要说出来
                return boards;
            }
            foreach (var other in Items(all).Select(row => Parse(row, "number")))
            {
                var own = boards.FirstOrDefault(b => b.Id == other.Id);
                if (own == null) boards.Add(other);
                else { own.Owner = other.Owner; own.Shared = false; }   // 管理员能看所有板子的日志
            }
            return boards.OrderBy(b => b.Id).ToList();
        }
    }

    /// 一块插着的板子是谁：8000 直接报 IMEI；780 不报，只能从它补发的日志里认 IMEI 后 4 位和语音账号。
    class BoardIdentity
    {
        static readonly Regex ImeiTailPattern = new Regex(@"\bBOARD .*\bimei \*\*\*(\d{4})\b");
        static readonly Regex SipPattern = new Regex(@"\b(?:SIP_REGISTERED|SIP_CREDENTIALS server assigned) (\d{3,6})\s*$");
        public volatile string Imei, ImeiTail, SipUser;

        /// 返回 true = 认出了新东西。
        public bool ReadLog(string line)
        {
            var tail = ImeiTailPattern.Match(line);
            if (tail.Success && ImeiTail != tail.Groups[1].Value) { ImeiTail = tail.Groups[1].Value; return true; }
            var sip = SipPattern.Match(line);
            if (sip.Success && SipUser != sip.Groups[1].Value) { SipUser = sip.Groups[1].Value; return true; }
            return false;
        }

        /// 板子对 info 命令的回复。返回 true = 就是这种回复（不用再往下传）。
        public bool ReadInfo(Dictionary<string, object> reply)
        {
            if (reply == null || CloudBoard.Text(reply, "t") != "info") return false;
            string imei = CloudBoard.Text(reply, "imei");
            if (Regex.IsMatch(imei, @"^\d{15}$")) Imei = imei;
            return true;
        }
    }

    /// 账号里的板子名单（主控给的），用来把串口对到名字和手机号。只放内存，不写这台电脑。
    static class BoardDirectory
    {
        static readonly object gate = new object();
        static List<CloudBoard> boards;
        static string account, triedAccount;
        static DateTime triedAt;
        static bool loading;
        static Dictionary<int, string> plugged = new Dictionary<int, string>();

        public static string CurrentAccount { get { return Settings.Token == null ? null : Settings.Server + " " + Settings.Email; } }

        public static void Store(string owner, List<CloudBoard> loaded)
        {
            lock (gate) { account = owner; boards = loaded; }
        }

        static List<CloudBoard> Boards()
        {
            string now = CurrentAccount;
            lock (gate) return now != null && now == account && boards != null ? boards : new List<CloudBoard>();
        }

        /// 隔 seconds 秒以上才去主控取一次；第一次取到（或换了账号）时调用 changed。
        public static void Refresh(int seconds, Action changed)
        {
            string now = CurrentAccount;
            if (now == null) return;
            lock (gate)
            {
                if (loading || (triedAccount == now && (DateTime.UtcNow - triedAt).TotalSeconds < seconds)) return;
                loading = true;
                triedAccount = now;
                triedAt = DateTime.UtcNow;
            }
            ThreadPool.QueueUserWorkItem(delegate
            {
                bool fresh = false;
                try
                {
                    string error;
                    bool empty = Boards().Count == 0;
                    var loaded = CloudBoard.Load(out error);
                    if (loaded != null && now == CurrentAccount) { Store(now, loaded); fresh = empty && loaded.Count > 0; }
                }
                catch (Exception) { }
                finally { lock (gate) loading = false; }
                if (fresh) changed();
            });
        }

        /// IMEI 对得上最准；没有就用语音账号，再没有用 IMEI 后 4 位（只有一块符合才算）。
        public static CloudBoard Find(BoardIdentity who)
        {
            if (who == null) return null;
            var all = Boards();
            if (who.Imei != null) return all.FirstOrDefault(b => b.Imei == who.Imei);
            var match = who.SipUser == null ? new List<CloudBoard>() : all.Where(b => b.SipUser == who.SipUser).ToList();
            if (match.Count != 1 && who.ImeiTail != null) match = all.Where(b => b.Imei.EndsWith(who.ImeiTail)).ToList();
            return match.Count == 1 ? match[0] : null;
        }

        /// 「我的卡  +86…」；没认出来返回 null。
        public static string Title(BoardIdentity who)
        {
            var board = Find(who);
            return board == null ? null : (board.Name + "  " + board.Number).Trim();
        }

        /// 串口下拉和托盘菜单里的选项：认出来的板子只列一项，写名字和手机号；没认出来的照旧列每个串口。
        public static List<KeyValuePair<string, string>> PortTitles(List<SerialDevice> devices, List<BoardEntry> rows, string selected)
        {
            var result = new List<KeyValuePair<string, string>>();
            var covered = new HashSet<string>();
            foreach (var row in rows.Where(x => !x.IsAuto))
            {
                string title = Title(row.Identity);
                if (title == null && row.Identity != null && row.Identity.Imei != null) title = "IMEI " + row.Identity.Imei;
                if (title == null || !devices.Any(d => d.Port == row.Port)) continue;
                // 以前手动选的是同一块板的另一个口：保留原来的值，选项仍然写这块板
                string port = selected != null && row.Ports.Contains(selected) ? selected : row.Port;
                result.Add(new KeyValuePair<string, string>(port, title + "  " + port));
                foreach (string each in row.Ports) covered.Add(each);
            }
            foreach (var device in devices.Where(d => !covered.Contains(d.Port)))
                result.Add(new KeyValuePair<string, string>(device.Port, (device.Name == "" ? "" : device.Name + "  ") + device.Port));
            return result;
        }

        public static void SetPlugged(List<BoardEntry> rows)
        {
            var now = new Dictionary<int, string>();
            foreach (var row in rows)
            {
                var board = Find(row.Identity);
                if (board != null) now[board.Id] = row.Port;
            }
            lock (gate) plugged = now;
        }

        public static string PortOf(CloudBoard board)
        {
            string port;
            lock (gate) return plugged.TryGetValue(board.Id, out port) ? port : "";
        }
    }

    class AllBoardsPage : UserControl
    {
        readonly Func<string, string, string> t;
        readonly ListView list;
        readonly Label note = new Label { AutoSize = true, Margin = new Padding(3, 7, 8, 0) };
        readonly Button refresh = new Button { AutoSize = true };
        readonly Button open = new Button { AutoSize = true, Enabled = false };
        readonly System.Windows.Forms.Timer timer = new System.Windows.Forms.Timer { Interval = 15000 };
        readonly Dictionary<int, BoardLogWindow> windows = new Dictionary<int, BoardLogWindow>();
        List<CloudBoard> boards = new List<CloudBoard>();
        string shownAccount;
        bool loading;

        public AllBoardsPage(Func<string, string, string> t, ListView list)
        {
            this.t = t;
            this.list = list;
            Dock = DockStyle.Fill;
            refresh.Text = t("刷新", "Refresh");
            open.Text = t("查看日志", "View Log");
            refresh.Click += delegate { Reload(); };
            open.Click += delegate { OpenSelected(); };
            list.MultiSelect = false;
            list.DoubleClick += delegate { OpenSelected(); };
            list.SelectedIndexChanged += delegate { open.Enabled = list.SelectedItems.Count > 0; };
            // 右键复制号码 / IMEI
            var menu = new ContextMenuStrip();
            menu.Items.Add(t("查看日志", "View Log"), null, delegate { OpenSelected(); });
            menu.Items.Add(t("复制手机号", "Copy Number"), null, delegate { var b = Selected(); if (b != null && b.Number != "") Clipboard.SetText(b.Number); });
            menu.Items.Add(t("复制 IMEI", "Copy IMEI"), null, delegate { var b = Selected(); if (b != null && b.Imei != "") Clipboard.SetText(b.Imei); });
            list.ContextMenuStrip = menu;
            var top = new FlowLayoutPanel { Dock = DockStyle.Top, AutoSize = true, Padding = new Padding(4) };
            top.Controls.AddRange(new Control[] { open, refresh, note });
            Controls.Add(list);
            Controls.Add(top);
            list.BringToFront();
            timer.Tick += delegate { if (Visible) Reload(); };
            timer.Start();
            VisibleChanged += delegate { if (Visible) Reload(); };
        }

        CloudBoard Selected()
        {
            return list.SelectedItems.Count == 0 ? null : list.SelectedItems[0].Tag as CloudBoard;
        }

        void OpenSelected()
        {
            var board = Selected();
            if (board == null) return;
            if (board.Shared)
            {
                MessageBox.Show(FindForm(), t("这块板子是别人共享给你的，只有机主能看日志。", "This board is shared with you. Only its owner can see the log."), AppName.Display);
                return;
            }
            BoardLogWindow window;
            if (!windows.TryGetValue(board.Id, out window) || window.IsDisposed)
            {
                window = new BoardLogWindow(t, board, FindForm().Icon);
                windows[board.Id] = window;
                window.Show();
            }
            else
            {
                if (window.WindowState == FormWindowState.Minimized) window.WindowState = FormWindowState.Normal;
                window.Activate();
            }
        }

        void Say(string text, bool bad)
        {
            note.Text = text;
            note.ForeColor = bad ? Color.DarkOrange : SystemColors.GrayText;
        }

        void Reload()
        {
            string account = BoardDirectory.CurrentAccount;
            if (account != shownAccount)
            {
                // 退出或换了账号：旧账号的板子和日志窗口都不留
                shownAccount = account;
                boards.Clear();
                Render();
                foreach (var window in windows.Values.Where(w => !w.IsDisposed).ToList()) window.Close();
                windows.Clear();
            }
            if (account == null) { Say(t("还没登录：到「脚本同步」页用 App 的账号登录，这里就会列出所有板子。", "Not signed in. Sign in on the Script Sync tab to list your boards."), true); return; }
            if (loading) return;
            loading = true;
            if (boards.Count == 0) Say(t("正在读取…", "Loading…"), false);
            ThreadPool.QueueUserWorkItem(delegate
            {
                string error;
                List<CloudBoard> loaded = null;
                try { loaded = CloudBoard.Load(out error); }
                catch (Exception problem) { error = problem.GetType().Name; }
                try
                {
                    BeginInvoke(new Action(() =>
                    {
                        loading = false;
                        if (account != shownAccount) return;
                        if (loaded != null) { boards = loaded; BoardDirectory.Store(account, loaded); Render(); }
                        if (error != null) Say(t("没读到最新的：", "Couldn't refresh: ") + error, true);
                        else Say(t("共 " + boards.Count + " 块，在线 " + boards.Count(b => b.Online) + " 块。双击看日志，右键复制号码。",
                                   boards.Count + " boards, " + boards.Count(b => b.Online) + " online. Double-click for the log."), false);
                    }));
                }
                catch (InvalidOperationException) { }
            });
        }

        string NetText(CloudBoard board)
        {
            if (board.Net == "wifi") return "Wi‑Fi" + (board.WifiRssi.HasValue ? "  " + board.WifiRssi + " dBm" : "");
            if (board.Net == "cellular") return "4G";
            if (board.Net == "usb") return t("电脑桥接", "PC bridge");
            return board.Net;
        }

        string StateText(CloudBoard board)
        {
            if (board.Online) return t("在线", "Online");
            if (board.LastSeen <= 0) return t("离线", "Offline");
            return t("离线，最后 ", "Offline since ") + BoardLogWindow.Local(board.LastSeen).ToString("MM-dd HH:mm");
        }

        void Render()
        {
            var selected = Selected();
            list.BeginUpdate();
            list.Items.Clear();
            foreach (var board in boards)
            {
                var item = new ListViewItem(new[] { board.Name, board.Number, board.Imei, BoardDirectory.PortOf(board), StateText(board), NetText(board), board.Version, board.Model,
                    board.Shared ? t("别人共享的", "Shared with me") : board.Owner }) { Tag = board };
                if (!board.Online) item.ForeColor = SystemColors.GrayText;
                list.Items.Add(item);
                if (selected != null && selected.Id == board.Id) item.Selected = true;
            }
            list.EndUpdate();
            open.Enabled = list.SelectedItems.Count > 0;
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing) timer.Dispose();
            base.Dispose(disposing);
        }
    }

    /// 一块板子的日志窗口，可以同时开几块对着看。旧的在上、新的在下，每 8 秒取一次新的。
    class BoardLogWindow : Form
    {
        [DllImport("user32.dll")]
        static extern IntPtr SendMessage(IntPtr window, int message, IntPtr wide, IntPtr extra);
        const int GetFirstVisibleLine = 0xCE, LineScroll = 0xB6;
        const int NewPages = 10, OlderPages = 3;   // 一页 200 行

        class Line { public long Id; public string Level, Text; }

        readonly Func<string, string, string> t;
        readonly CloudBoard board;
        readonly TextBox box = new TextBox { Multiline = true, ReadOnly = true, ScrollBars = ScrollBars.Both, WordWrap = false, Dock = DockStyle.Fill, BackColor = SystemColors.Window, MaxLength = 0 };
        readonly Label note = new Label { AutoSize = true, Margin = new Padding(3, 4, 3, 4) };
        readonly Button now = new Button { AutoSize = true };
        readonly Button older = new Button { AutoSize = true, Enabled = false };
        readonly CheckBox keep = new CheckBox { AutoSize = true, AutoCheck = false, Margin = new Padding(8, 7, 3, 0) };
        readonly CheckBox warnings = new CheckBox { AutoSize = true, Margin = new Padding(8, 7, 3, 0) };
        readonly CheckBox follow = new CheckBox { AutoSize = true, Checked = true, Margin = new Padding(8, 7, 3, 0) };
        readonly System.Windows.Forms.Timer timer = new System.Windows.Forms.Timer { Interval = 8000 };
        SortedDictionary<long, Line> lines = new SortedDictionary<long, Line>();
        bool busy, loadedOnce;
        string message;          // 按钮操作的结果，盖过默认提示
        bool messageBad;
        DateTime messageUntil;

        public static DateTime Local(double epoch)
        {
            return new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc).AddSeconds(epoch).ToLocalTime();
        }

        public BoardLogWindow(Func<string, string, string> t, CloudBoard board, Icon icon)
        {
            this.t = t;
            this.board = board;
            Icon = icon;
            Font = SystemFonts.MessageBoxFont;
            Text = t("日志", "Log") + "  " + board.Name + "  " + board.Number + "  IMEI " + board.Imei;
            float scale;
            using (var graphics = CreateGraphics()) scale = graphics.DpiX / 96F;
            var area = Screen.FromPoint(Cursor.Position).WorkingArea;
            Size = new Size(Math.Min((int)(940 * scale), area.Width), Math.Min((int)(600 * scale), area.Height));
            StartPosition = FormStartPosition.CenterScreen;
            box.Font = new Font("Consolas", 9.5F);

            now.Text = t("取最近的日志", "Fetch Recent");
            older.Text = t("更早的", "Older");
            keep.Text = t("连续记录 24 小时", "Record for 24 h");
            warnings.Text = t("只看警告和错误", "Warnings only");
            follow.Text = t("自动滚到最新", "Follow");
            var copy = new Button { AutoSize = true, Text = t("复制", "Copy") };
            var save = new Button { AutoSize = true, Text = t("保存…", "Save…") };
            now.Click += delegate
            {
                Send("/logs/now", new Dictionary<string, object>(),
                     t("已让板子上传，在线的话一两分钟内会出现在下面。", "Asked the board to upload. Lines appear below within a minute or two if it's online."));
            };
            keep.Click += delegate
            {
                bool turnOn = !keep.Checked;
                Send("/logs", new Dictionary<string, object> { { "minutes", turnOn ? 1440 : 0 } },
                     turnOn ? t("已打开，接下来 24 小时的日志都会留在服务器上。", "On. The next 24 hours are kept on the server.") : t("已关闭连续记录。", "Recording is off."));
            };
            older.Click += delegate { Fetch(true); };
            warnings.CheckedChanged += delegate { Render(false); };
            follow.CheckedChanged += delegate { if (follow.Checked) ScrollToEnd(); };
            copy.Click += delegate { if (box.TextLength > 0) Clipboard.SetText(box.Text); };
            save.Click += delegate
            {
                using (var dialog = new SaveFileDialog { Filter = "TXT|*.txt", FileName = "SimVoice-" + board.Id + "-" + DateTime.Now.ToString("MMdd-HHmm") + ".txt" })
                {
                    if (dialog.ShowDialog(this) != DialogResult.OK) return;
                    try { File.WriteAllText(dialog.FileName, box.Text, new UTF8Encoding(true)); }
                    catch (Exception error) { MessageBox.Show(this, error.Message, AppName.Display); }
                }
            };
            var top = new FlowLayoutPanel { Dock = DockStyle.Top, AutoSize = true, Padding = new Padding(6, 6, 6, 0) };
            top.Controls.AddRange(new Control[] { now, older, copy, save, keep, warnings, follow });
            var info = new FlowLayoutPanel { Dock = DockStyle.Top, AutoSize = true, Padding = new Padding(6, 0, 6, 4) };
            info.Controls.Add(note);
            Controls.Add(box);
            Controls.Add(info);
            Controls.Add(top);
            box.BringToFront();
            timer.Tick += delegate { Fetch(false); };
            Shown += delegate { Say(t("正在读取…", "Loading…"), false); Fetch(false); timer.Start(); };
            FormClosed += delegate { timer.Dispose(); };
        }

        string Path { get { return "/v1/devices/" + board.Id; } }

        void Say(string text, bool bad)
        {
            note.Text = text;
            note.ForeColor = bad ? Color.DarkOrange : SystemColors.GrayText;
        }

        void Flash(string text, bool bad)
        {
            message = text;
            messageBad = bad;
            messageUntil = DateTime.UtcNow.AddSeconds(30);
            Say(text, bad);
        }

        void Send(string path, Dictionary<string, object> body, string done)
        {
            now.Enabled = keep.Enabled = false;
            ThreadPool.QueueUserWorkItem(delegate
            {
                int status;
                string error;
                var reply = ScriptSync.Api("POST", Path + path, body, out status, out error);
                try
                {
                    BeginInvoke(new Action(() =>
                    {
                        now.Enabled = keep.Enabled = true;
                        Flash(reply != null ? done : t("没成功：", "Failed: ") + error, reply == null);
                        Fetch(false);
                    }));
                }
                catch (InvalidOperationException) { }
            });
        }

        /// 后台取日志：older = 往前翻几页；否则从最新的往回取，直到接上已有的。
        void Fetch(bool back)
        {
            if (busy) return;
            busy = true;
            older.Enabled = false;
            long newest = lines.Count == 0 ? 0 : lines.Keys.Last(), oldest = lines.Count == 0 ? 0 : lines.Keys.First();
            ThreadPool.QueueUserWorkItem(delegate
            {
                var found = new List<Line>();
                string error = null;
                bool more = false, joined = false;
                double until = 0;
                long before = back ? oldest : 0;
                int pages = back ? OlderPages : newest == 0 ? 1 : NewPages;
                for (int page = 0; page < pages; page++)
                {
                    int status;
                    var reply = ScriptSync.Api("GET", Path + "/logs" + (before > 0 ? "?before=" + before : ""), null, out status, out error);
                    if (reply == null) break;
                    until = CloudBoard.Number64(reply, "log_until");
                    more = CloudBoard.Text(reply, "more") == "True";
                    foreach (var row in CloudBoard.Items(reply))
                    {
                        long id = (long)CloudBoard.Number64(row, "id");
                        before = id;
                        if (!back && id <= newest) { joined = true; break; }
                        string stamp = CloudBoard.Text(row, "t"), level = CloudBoard.Text(row, "lv");
                        found.Add(new Line { Id = id, Level = level, Text = stamp.PadRight(14) + "  " + level + "  " + CloudBoard.Text(row, "line") });
                    }
                    if (joined || !more) break;
                }
                try { BeginInvoke(new Action(() => Merge(found, back, error, more, joined, newest != 0, until))); }
                catch (InvalidOperationException) { }
            });
        }

        void Merge(List<Line> found, bool back, string error, bool more, bool joined, bool hadLines, double until)
        {
            busy = false;
            if (error != null)
            {
                older.Enabled = lines.Count > 0;
                // 取到一半断了：这次的丢掉，下次重取，免得中间缺一段却看不出来
                Say(t("没读到：", "Couldn't load: ") + error, true);
                return;
            }
            // 中间隔得太多没接上（窗口开着但断网很久）：只留新的，旧的可以再点「更早的」
            if (!back && hadLines && !joined && found.Count > 0) lines.Clear();
            foreach (var line in found) lines[line.Id] = line;
            if (back || !hadLines || (!joined && found.Count > 0)) hasMore = more;
            older.Enabled = hasMore && lines.Count > 0;
            keep.Checked = until > 0;
            if (found.Count > 0 || !loadedOnce) Render(back);
            loadedOnce = true;
            if (message != null && DateTime.UtcNow < messageUntil) { Say(message, messageBad); return; }
            message = null;
            string state = until > 0 ? t("正在连续记录，到 ", "Recording until ") + Local(until).ToString("MM-dd HH:mm") + t(" 自动关。", ".") : "";
            if (lines.Count == 0)
                Say(state + t("服务器上还没有这块板的日志。点「取最近的日志」让它传一次。", "No log on the server yet. Click Fetch Recent."), false);
            else
                Say(state + t("共 " + lines.Count + " 行，时间是北京时间。号码只留后 4 位，短信内容不记录。",
                              lines.Count + " lines, Beijing time. Numbers are masked and SMS text is never logged."), false);
        }

        bool hasMore;

        void Render(bool keptBelow)
        {
            int first = (int)SendMessage(box.Handle, GetFirstVisibleLine, IntPtr.Zero, IntPtr.Zero);
            int before = box.TextLength == 0 ? 0 : box.Lines.Length;
            box.Text = string.Join("\r\n", lines.Values.Where(x => !warnings.Checked || x.Level == "W" || x.Level == "E").Select(x => x.Text));
            if (keptBelow)
            {
                // 往前翻：停在原来看的那一行
                int added = (box.TextLength == 0 ? 0 : box.Lines.Length) - before;
                SendMessage(box.Handle, LineScroll, IntPtr.Zero, new IntPtr(first + Math.Max(0, added)));
                follow.Checked = false;
            }
            else if (follow.Checked) ScrollToEnd();
            else SendMessage(box.Handle, LineScroll, IntPtr.Zero, new IntPtr(first));
        }

        void ScrollToEnd()
        {
            box.SelectionStart = box.TextLength;
            box.SelectionLength = 0;
            box.ScrollToCaret();
            // 停在行首，长行不会把画面推到右边
            int start = box.GetFirstCharIndexOfCurrentLine();
            if (start >= 0) { box.SelectionStart = start; box.ScrollToCaret(); }
        }
    }
}
