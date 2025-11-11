#!/bin/bash

# 多协议节点管理面板一键部署脚本
# 支持 x-ui 所有协议：VMess、VLESS、Trojan、Shadowsocks、Dokodemo-door、SOCKS、HTTP

set -e

# 颜色定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# 日志函数
log_info() {
    echo -e "${BLUE}[INFO]${NC} $1"
}

log_success() {
    echo -e "${GREEN}[SUCCESS]${NC} $1"
}

log_warning() {
    echo -e "${YELLOW}[WARNING]${NC} $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

# 检查root权限
check_root() {
    if [[ $EUID -ne 0 ]]; then
        log_error "此脚本必须以root权限运行"
        exit 1
    fi
}

# 检查系统
check_system() {
    if [[ -f /etc/redhat-release ]]; then
        SYSTEM="centos"
    elif grep -Eqi "debian" /etc/issue; then
        SYSTEM="debian"
    elif grep -Eqi "ubuntu" /etc/issue; then
        SYSTEM="ubuntu"
    else
        log_error "不支持的操作系统"
        exit 1
    fi
    log_info "检测到系统: $SYSTEM"
}

# 安装依赖
install_dependencies() {
    log_info "安装系统依赖..."
    
    if [[ $SYSTEM == "centos" ]]; then
        yum update -y
        yum install -y python3 python3-pip sqlite3 firewalld curl wget git nginx
        systemctl enable firewalld
        systemctl start firewalld
    else
        apt update -y
        apt install -y python3 python3-pip sqlite3 firewalld curl wget git nginx
        systemctl enable firewalld
        systemctl start firewalld
    fi
    
    log_info "安装Python依赖..."
    pip3 install flask requests
}

# 配置防火墙
setup_firewall() {
    log_info "配置防火墙..."
    
    # 开放管理面板端口
    firewall-cmd --permanent --add-port=5000/tcp
    # 开放x-ui面板端口
    firewall-cmd --permanent --add-port=54321/tcp
    # 开放节点端口范围
    firewall-cmd --permanent --add-port=10000-30000/tcp
    firewall-cmd --permanent --add-port=10000-30000/udp
    # 开放HTTP/HTTPS端口
    firewall-cmd --permanent --add-port=80/tcp
    firewall-cmd --permanent --add-port=443/tcp
    firewall-cmd --reload
    
    log_success "防火墙配置完成"
}

# 创建项目目录结构
create_directories() {
    log_info "创建项目目录..."
    
    mkdir -p /opt/xui-node-manager/{templates,scripts,configs,logs,ssl}
    
    log_success "目录创建完成"
}

# 安装x-ui面板
install_xui() {
    log_info "安装x-ui面板..."
    
    # 下载并安装x-ui
    bash <(curl -Ls https://raw.githubusercontent.com/vaxilu/x-ui/master/install.sh)
    
    # 等待x-ui安装完成
    sleep 10
    
    # 检查x-ui是否运行
    if systemctl status x-ui | grep -q "active (running)"; then
        log_success "x-ui面板安装完成"
        
        # 获取默认用户名密码
        log_info "x-ui面板访问信息:"
        log_info "地址: http://你的服务器IP:54321"
        log_info "用户名: admin"
        log_info "密码: admin"
        log_warning "请首次登录后立即修改密码!"
    else
        log_error "x-ui面板安装失败，请检查日志"
        exit 1
    fi
}

# 创建管理面板应用
create_app() {
    log_info "创建管理面板应用..."
    
    cat > /opt/xui-node-manager/app.py << 'EOF'
from flask import Flask, render_template, request, jsonify, session, redirect, url_for
import sqlite3
import json
import requests
import base64
from datetime import datetime, timedelta
import uuid
import re
import os

app = Flask(__name__)
app.secret_key = 'your-secret-key-change-this'

# x-ui API配置
XUI_HOST = "http://127.0.0.1:54321"
XUI_USERNAME = "admin"
XUI_PASSWORD = "admin"

def get_xui_token():
    """获取x-ui API令牌"""
    try:
        auth_data = {
            "username": XUI_USERNAME,
            "password": XUI_PASSWORD
        }
        response = requests.post(f"{XUI_HOST}/login", data=auth_data)
        if response.status_code == 200:
            return response.cookies.get('session')
        return None
    except Exception as e:
        print(f"获取x-ui令牌失败: {e}")
        return None

def xui_api_request(endpoint, method="GET", data=None):
    """发送x-ui API请求"""
    try:
        token = get_xui_token()
        if not token:
            return None
            
        cookies = {'session': token}
        url = f"{XUI_HOST}{endpoint}"
        
        if method == "GET":
            response = requests.get(url, cookies=cookies)
        elif method == "POST":
            response = requests.post(url, json=data, cookies=cookies)
        elif method == "PUT":
            response = requests.put(url, json=data, cookies=cookies)
        elif method == "DELETE":
            response = requests.delete(url, cookies=cookies)
            
        if response.status_code == 200:
            return response.json()
        return None
    except Exception as e:
        print(f"x-ui API请求失败: {e}")
        return None

# 初始化数据库
def init_db():
    conn = sqlite3.connect('/opt/xui-node-manager/nodes.db')
    c = conn.cursor()
    
    # 创建节点表
    c.execute('''
        CREATE TABLE IF NOT EXISTS nodes
        (id INTEGER PRIMARY KEY AUTOINCREMENT,
         name TEXT NOT NULL,
         protocol TEXT NOT NULL,
         port INTEGER NOT NULL,
         user_id TEXT UNIQUE NOT NULL,
         expire_time TIMESTAMP,
         traffic_limit INTEGER DEFAULT 0,
         used_traffic INTEGER DEFAULT 0,
         status TEXT DEFAULT 'active',
         config_json TEXT,
         created_time TIMESTAMP DEFAULT CURRENT_TIMESTAMP)
    ''')
    
    # 创建用户访问表
    c.execute('''
        CREATE TABLE IF NOT EXISTS user_access
        (id INTEGER PRIMARY KEY AUTOINCREMENT,
         node_id INTEGER NOT NULL,
         user_token TEXT UNIQUE NOT NULL,
         expire_time TIMESTAMP NOT NULL,
         created_time TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
         FOREIGN KEY (node_id) REFERENCES nodes (id))
    ''')
    
    conn.commit()
    conn.close()

# 获取数据库连接
def get_db_connection():
    conn = sqlite3.connect('/opt/xui-node-manager/nodes.db')
    conn.row_factory = sqlite3.Row
    return conn

# 协议配置模板
PROTOCOL_TEMPLATES = {
    "vmess": {
        "protocol": "vmess",
        "settings": {
            "clients": [
                {
                    "id": "",
                    "alterId": 0,
                    "email": "user@example.com"
                }
            ]
        },
        "streamSettings": {
            "network": "tcp",
            "security": "none"
        }
    },
    "vless": {
        "protocol": "vless",
        "settings": {
            "clients": [
                {
                    "id": "",
                    "flow": "",
                    "email": "user@example.com"
                }
            ]
        },
        "streamSettings": {
            "network": "tcp",
            "security": "none"
        }
    },
    "trojan": {
        "protocol": "trojan",
        "settings": {
            "clients": [
                {
                    "password": "",
                    "email": "user@example.com",
                    "flow": ""
                }
            ]
        },
        "streamSettings": {
            "network": "tcp",
            "security": "tls",
            "tlsSettings": {
                "serverName": "your-domain.com",
                "certificates": [
                    {
                        "certificateFile": "/etc/x-ui/server.crt",
                        "keyFile": "/etc/x-ui/server.key"
                    }
                ]
            }
        }
    },
    "shadowsocks": {
        "protocol": "shadowsocks",
        "settings": {
            "method": "aes-256-gcm",
            "password": ""
        }
    },
    "socks": {
        "protocol": "socks",
        "settings": {
            "auth": "password",
            "accounts": [
                {
                    "user": "",
                    "pass": ""
                }
            ],
            "udp": True
        }
    },
    "http": {
        "protocol": "http",
        "settings": {
            "accounts": [
                {
                    "user": "",
                    "pass": ""
                }
            ]
        }
    },
    "dokodemo-door": {
        "protocol": "dokodemo-door",
        "settings": {
            "address": "8.8.8.8",
            "port": 53,
            "network": "tcp,udp"
        }
    }
}

def create_inbound_config(protocol, port, user_config):
    """创建x-ui入站配置"""
    template = PROTOCOL_TEMPLATES.get(protocol, {}).copy()
    
    if not template:
        return None
        
    template["port"] = port
    template["listen"] = "0.0.0.0"
    
    # 根据协议设置用户配置
    if protocol in ["vmess", "vless"]:
        template["settings"]["clients"][0]["id"] = user_config.get("id", str(uuid.uuid4()))
        template["settings"]["clients"][0]["email"] = user_config.get("email", f"user-{port}@xui.com")
    elif protocol == "trojan":
        template["settings"]["clients"][0]["password"] = user_config.get("password", str(uuid.uuid4()))
    elif protocol in ["shadowsocks"]:
        template["settings"]["password"] = user_config.get("password", str(uuid.uuid4()))
    elif protocol in ["socks", "http"]:
        template["settings"]["accounts"][0]["user"] = user_config.get("username", f"user-{port}")
        template["settings"]["accounts"][0]["pass"] = user_config.get("password", str(uuid.uuid4()))
    
    return template

@app.route('/')
def index():
    """管理面板首页"""
    if 'username' not in session:
        return redirect(url_for('login'))
    
    conn = get_db_connection()
    
    # 获取所有节点
    nodes = conn.execute('''
        SELECT n.*, ua.user_token, ua.expire_time as user_expire 
        FROM nodes n 
        LEFT JOIN user_access ua ON n.id = ua.node_id
        ORDER BY n.created_time DESC
    ''').fetchall()
    
    # 从x-ui获取入站列表
    xui_inbounds = xui_api_request("/panel/api/inbounds") or {}
    inbound_list = xui_inbounds.get("obj", [])
    
    # 合并数据
    nodes_list = []
    for node in nodes:
        node_dict = dict(node)
        
        # 查找对应的x-ui入站
        for inbound in inbound_list:
            if str(inbound.get('port')) == str(node_dict['port']):
                node_dict['xui_data'] = inbound
                break
        
        # 计算状态
        if node_dict['user_expire']:
            expire_date = datetime.fromisoformat(node_dict['user_expire'])
            remaining_days = (expire_date - datetime.now()).days
            node_dict['remaining_days'] = max(0, remaining_days)
            node_dict['status'] = 'active' if remaining_days > 0 else 'expired'
        else:
            node_dict['remaining_days'] = 0
            node_dict['status'] = 'inactive'
            
        nodes_list.append(node_dict)
    
    conn.close()
    
    return render_template('index.html', 
                         nodes=nodes_list, 
                         protocols=list(PROTOCOL_TEMPLATES.keys()))

@app.route('/login', methods=['GET', 'POST'])
def login():
    """登录页面"""
    if request.method == 'POST':
        username = request.form.get('username')
        password = request.form.get('password')
        
        # 简单的认证 - 在生产环境中应该使用更安全的方式
        if username == 'admin' and password == 'admin':
            session['username'] = username
            return redirect(url_for('index'))
        else:
            return render_template('login.html', error='用户名或密码错误')
    
    return render_template('login.html')

@app.route('/logout')
def logout():
    """退出登录"""
    session.pop('username', None)
    return redirect(url_for('login'))

@app.route('/add_node', methods=['POST'])
def add_node():
    """添加节点"""
    if 'username' not in session:
        return jsonify({'success': False, 'message': '请先登录'})
    
    data = request.get_json()
    
    name = data.get('name', '').strip()
    protocol = data.get('protocol', 'vmess')
    port = data.get('port', '')
    
    if not all([name, protocol, port]):
        return jsonify({'success': False, 'message': '所有字段都是必填的'})
    
    try:
        port = int(port)
        if not (10000 <= port <= 30000):
            return jsonify({'success': False, 'message': '端口号必须在10000-30000之间'})
    except ValueError:
        return jsonify({'success': False, 'message': '端口号必须是数字'})
    
    # 生成用户配置
    user_id = str(uuid.uuid4())
    user_config = {
        "id": user_id,
        "email": f"{name}@xui.com",
        "password": str(uuid.uuid4())
    }
    
    # 创建入站配置
    inbound_config = create_inbound_config(protocol, port, user_config)
    if not inbound_config:
        return jsonify({'success': False, 'message': '不支持的协议类型'})
    
    # 添加到x-ui
    add_data = {
        "up": 0,
        "down": 0,
        "total": 0,
        "remark": name,
        "enable": True,
        "expiryTime": 0,
        "listen": "",
        "port": port,
        "protocol": protocol,
        "settings": json.dumps(inbound_config["settings"]),
        "streamSettings": json.dumps(inbound_config.get("streamSettings", {}))
    }
    
    result = xui_api_request("/panel/api/inbounds", "POST", add_data)
    if not result:
        return jsonify({'success': False, 'message': '添加到x-ui失败'})
    
    # 保存到数据库
    conn = get_db_connection()
    
    try:
        # 检查是否已存在相同端口的节点
        existing = conn.execute(
            'SELECT id FROM nodes WHERE port = ?', (port,)
        ).fetchone()
        
        if existing:
            return jsonify({'success': False, 'message': '已存在相同端口的节点'})
        
        # 插入新节点
        conn.execute('''
            INSERT INTO nodes (name, protocol, port, user_id, config_json)
            VALUES (?, ?, ?, ?, ?)
        ''', (name, protocol, port, user_id, json.dumps(inbound_config)))
        
        conn.commit()
        node_id = conn.lastrowid
        
        return jsonify({
            'success': True, 
            'message': '节点添加成功',
            'node_id': node_id
        })
        
    except Exception as e:
        conn.rollback()
        return jsonify({'success': False, 'message': f'添加失败: {str(e)}'})
    finally:
        conn.close()

@app.route('/generate_link/<int:node_id>', methods=['POST'])
def generate_link(node_id):
    """生成分享链接"""
    if 'username' not in session:
        return jsonify({'success': False, 'message': '请先登录'})
    
    data = request.get_json()
    duration_type = data.get('duration_type', 'months')
    duration_value = data.get('duration_value', 1)
    
    # 计算过期时间
    if duration_type == 'hours':
        expire_time = datetime.now() + timedelta(hours=int(duration_value))
    elif duration_type == 'days':
        expire_time = datetime.now() + timedelta(days=int(duration_value))
    elif duration_type == 'months':
        expire_time = datetime.now() + timedelta(days=30*int(duration_value))
    elif duration_type == 'years':
        expire_time = datetime.now() + timedelta(days=365*int(duration_value))
    else:
        expire_time = datetime.now() + timedelta(days=30)
    
    conn = get_db_connection()
    
    # 获取节点信息
    node = conn.execute('SELECT * FROM nodes WHERE id = ?', (node_id,)).fetchone()
    if not node:
        return jsonify({'success': False, 'message': '节点不存在'})
    
    node_dict = dict(node)
    
    # 生成唯一用户token
    user_token = str(uuid.uuid4())
    
    # 删除该节点现有的访问记录
    conn.execute('DELETE FROM user_access WHERE node_id = ?', (node_id,))
    
    # 插入新的访问记录
    conn.execute('''
        INSERT INTO user_access (node_id, user_token, expire_time)
        VALUES (?, ?, ?)
    ''', (node_id, user_token, expire_time.isoformat()))
    
    # 更新节点过期时间
    conn.execute('UPDATE nodes SET expire_time = ? WHERE id = ?', 
                (expire_time.isoformat(), node_id))
    
    conn.commit()
    conn.close()
    
    # 生成分享链接
    share_links = generate_share_links(node_dict, user_token)
    
    return jsonify({
        'success': True,
        'user_token': user_token,
        'expire_time': expire_time.strftime('%Y-%m-%d %H:%M:%S'),
        'share_links': share_links
    })

def generate_share_links(node_dict, user_token):
    """生成分享链接"""
    links = {}
    config = json.loads(node_dict['config_json'])
    
    if node_dict['protocol'] == 'vmess':
        vmess_config = {
            "v": "2",
            "ps": node_dict['name'],
            "add": request.host.split(':')[0],
            "port": node_dict['port'],
            "id": config['settings']['clients'][0]['id'],
            "aid": 0,
            "scy": "auto",
            "net": "tcp",
            "type": "none",
            "host": "",
            "path": "",
            "tls": "none"
        }
        encoded_config = base64.b64encode(json.dumps(vmess_config).encode()).decode()
        links['vmess'] = f"vmess://{encoded_config}"
    
    elif node_dict['protocol'] == 'vless':
        links['vless'] = f"vless://{config['settings']['clients'][0]['id']}@{request.host.split(':')[0]}:{node_dict['port']}?type=tcp&security=none#{node_dict['name']}"
    
    elif node_dict['protocol'] == 'trojan':
        links['trojan'] = f"trojan://{config['settings']['clients'][0]['password']}@{request.host.split(':')[0]}:{node_dict['port']}?sni=your-domain.com&type=tcp#{node_dict['name']}"
    
    elif node_dict['protocol'] == 'shadowsocks':
        method = "aes-256-gcm"
        password = config['settings']['password']
        encoded_config = base64.b64encode(f"{method}:{password}".encode()).decode()
        links['shadowsocks'] = f"ss://{encoded_config}@{request.host.split(':')[0]}:{node_dict['port']}#{node_dict['name']}"
    
    elif node_dict['protocol'] == 'socks':
        username = config['settings']['accounts'][0]['user']
        password = config['settings']['accounts'][0]['pass']
        links['socks'] = f"socks://{username}:{password}@{request.host.split(':')[0]}:{node_dict['port']}#{node_dict['name']}"
    
    elif node_dict['protocol'] == 'http':
        username = config['settings']['accounts'][0]['user']
        password = config['settings']['accounts'][0]['pass']
        links['http'] = f"http://{username}:{password}@{request.host.split(':')[0]}:{node_dict['port']}#{node_dict['name']}"
    
    return links

@app.route('/update_time/<int:node_id>', methods=['POST'])
def update_time(node_id):
    """更新使用时间"""
    if 'username' not in session:
        return jsonify({'success': False, 'message': '请先登录'})
    
    data = request.get_json()
    duration_type = data.get('duration_type', 'months')
    duration_value = data.get('duration_value', 1)
    
    conn = get_db_connection()
    
    access = conn.execute(
        'SELECT * FROM user_access WHERE node_id = ?', (node_id,)
    ).fetchone()
    
    if access:
        current_expire = datetime.fromisoformat(access['expire_time'])
        if current_expire < datetime.now():
            current_expire = datetime.now()
        
        if duration_type == 'hours':
            new_expire_time = current_expire + timedelta(hours=int(duration_value))
        elif duration_type == 'days':
            new_expire_time = current_expire + timedelta(days=int(duration_value))
        elif duration_type == 'months':
            new_expire_time = current_expire + timedelta(days=30*int(duration_value))
        elif duration_type == 'years':
            new_expire_time = current_expire + timedelta(days=365*int(duration_value))
        else:
            new_expire_time = current_expire + timedelta(days=30)
        
        conn.execute('UPDATE user_access SET expire_time = ? WHERE node_id = ?', 
                    (new_expire_time.isoformat(), node_id))
        conn.execute('UPDATE nodes SET expire_time = ? WHERE id = ?', 
                    (new_expire_time.isoformat(), node_id))
    else:
        return jsonify({'success': False, 'message': '请先生成分享链接'})
    
    conn.commit()
    conn.close()
    
    return jsonify({
        'success': True,
        'new_expire_time': new_expire_time.strftime('%Y-%m-%d %H:%M:%S')
    })

@app.route('/disable_node/<int:node_id>', methods=['POST'])
def disable_node(node_id):
    """禁用节点"""
    if 'username' not in session:
        return jsonify({'success': False, 'message': '请先登录'})
    
    conn = get_db_connection()
    
    # 设置过期时间为当前时间
    now = datetime.now().isoformat()
    conn.execute('UPDATE user_access SET expire_time = ? WHERE node_id = ?', 
                (now, node_id))
    conn.execute('UPDATE nodes SET expire_time = ? WHERE id = ?', 
                (now, node_id))
    
    conn.commit()
    conn.close()
    
    return jsonify({'success': True})

@app.route('/delete_node/<int:node_id>', methods=['POST'])
def delete_node(node_id):
    """删除节点"""
    if 'username' not in session:
        return jsonify({'success': False, 'message': '请先登录'})
    
    conn = get_db_connection()
    
    try:
        # 获取节点信息
        node = conn.execute('SELECT * FROM nodes WHERE id = ?', (node_id,)).fetchone()
        if node:
            node_dict = dict(node)
            # 从x-ui删除入站
            xui_api_request(f"/panel/api/inbounds/{node_dict['port']}", "DELETE")
        
        # 删除数据库记录
        conn.execute('DELETE FROM user_access WHERE node_id = ?', (node_id,))
        conn.execute('DELETE FROM nodes WHERE id = ?', (node_id,))
        conn.commit()
        
        return jsonify({'success': True, 'message': '节点删除成功'})
        
    except Exception as e:
        conn.rollback()
        return jsonify({'success': False, 'message': f'删除失败: {str(e)}'})
    finally:
        conn.close()

@app.route('/api/nodes')
def api_nodes():
    """API: 获取所有节点"""
    conn = get_db_connection()
    nodes = conn.execute('SELECT * FROM nodes').fetchall()
    conn.close()
    
    nodes_list = []
    for node in nodes:
        node_dict = dict(node)
        nodes_list.append(node_dict)
    
    return jsonify(nodes_list)

if __name__ == '__main__':
    init_db()
    app.run(debug=True, host='0.0.0.0', port=5000)
EOF

    log_success "管理面板应用创建完成"
}

# 创建前端模板
create_templates() {
    log_info "创建前端模板..."
    
    # 登录页面
    cat > /opt/xui-node-manager/templates/login.html << 'EOF'
<!DOCTYPE html>
<html lang="zh-CN">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>登录 - 多协议节点管理面板</title>
    <style>
        * { margin: 0; padding: 0; box-sizing: border-box; }
        body { 
            font-family: 'Segoe UI', Tahoma, Geneva, Verdana, sans-serif; 
            background: linear-gradient(135deg, #667eea 0%, #764ba2 100%);
            min-height: 100vh; display: flex; align-items: center; justify-content: center;
        }
        .login-container {
            background: white; padding: 40px; border-radius: 15px;
            box-shadow: 0 20px 40px rgba(0,0,0,0.1); width: 100%; max-width: 400px;
        }
        .login-header {
            text-align: center; margin-bottom: 30px;
        }
        .login-header h1 {
            color: #2c3e50; margin-bottom: 10px;
        }
        .form-group {
            margin-bottom: 20px;
        }
        .form-label {
            display: block; margin-bottom: 8px; font-weight: bold; color: #495057;
        }
        .form-control {
            width: 100%; padding: 12px; border: 1px solid #ced4da; border-radius: 6px;
            font-size: 1em; transition: border-color 0.3s;
        }
        .form-control:focus {
            border-color: #3498db; outline: none;
        }
        .btn {
            width: 100%; padding: 12px; border: none; border-radius: 6px;
            background: #3498db; color: white; font-size: 1.1em; cursor: pointer;
            transition: background 0.3s;
        }
        .btn:hover {
            background: #2980b9;
        }
        .error-message {
            color: #e74c3c; text-align: center; margin-top: 15px;
        }
    </style>
</head>
<body>
    <div class="login-container">
        <div class="login-header">
            <h1>多协议节点管理面板</h1>
            <p>支持所有主流协议</p>
        </div>
        
        <form method="POST">
            <div class="form-group">
                <label class="form-label">用户名</label>
                <input type="text" class="form-control" name="username" required>
            </div>
            <div class="form-group">
                <label class="form-label">密码</label>
                <input type="password" class="form-control" name="password" required>
            </div>
            <button type="submit" class="btn">登录</button>
            
            {% if error %}
            <div class="error-message">{{ error }}</div>
            {% endif %}
        </form>
        
        <div style="margin-top: 20px; text-align: center; color: #7f8c8d; font-size: 0.9em;">
            默认用户名: admin, 密码: admin
        </div>
    </div>
</body>
</html>
EOF

    # 主页面
    cat > /opt/xui-node-manager/templates/index.html << 'EOF'
<!DOCTYPE html>
<html lang="zh-CN">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>多协议节点管理面板</title>
    <style>
        * { margin: 0; padding: 0; box-sizing: border-box; }
        body { 
            font-family: 'Segoe UI', Tahoma, Geneva, Verdana, sans-serif; 
            background: #f8f9fa; color: #333;
        }
        .header { 
            background: linear-gradient(135deg, #2c3e50, #3498db); 
            color: white; padding: 20px 30px; 
            display: flex; justify-content: space-between; align-items: center;
        }
        .header h1 { font-size: 1.8em; }
        .user-info { display: flex; align-items: center; gap: 15px; }
        .logout-btn {
            background: rgba(255,255,255,0.2); color: white; border: 1px solid rgba(255,255,255,0.3);
            padding: 8px 15px; border-radius: 4px; cursor: pointer; text-decoration: none;
        }
        .logout-btn:hover { background: rgba(255,255,255,0.3); }
        
        .container { padding: 30px; max-width: 1400px; margin: 0 auto; }
        .controls { 
            background: white; padding: 20px; border-radius: 10px;
            box-shadow: 0 2px 10px rgba(0,0,0,0.1); margin-bottom: 30px;
        }
        .control-buttons { display: flex; gap: 15px; flex-wrap: wrap; }
        
        .node-grid { 
            display: grid; grid-template-columns: repeat(auto-fill, minmax(400px, 1fr));
            gap: 20px; 
        }
        .node-card { 
            background: white; border-radius: 10px; padding: 25px;
            box-shadow: 0 2px 10px rgba(0,0,0,0.1); transition: transform 0.3s;
            position: relative;
        }
        .node-card:hover { transform: translateY(-5px); }
        .node-header { 
            display: flex; justify-content: space-between; align-items: center;
            margin-bottom: 15px; 
        }
        .node-name { font-size: 1.3em; font-weight: bold; color: #2c3e50; }
        .node-protocol { 
            background: #3498db; color: white; padding: 4px 12px; 
            border-radius: 20px; font-size: 0.9em; 
        }
        .node-info { margin: 15px 0; color: #6c757d; }
        .time-control { 
            background: #e8f4fd; padding: 15px; border-radius: 8px; margin: 15px 0; 
        }
        .time-display { font-size: 1em; margin-bottom: 10px; }
        .remaining-days { font-weight: bold; color: #e74c3c; }
        .btn-group { display: flex; gap: 8px; flex-wrap: wrap; }
        .btn {
            padding: 8px 15px; border: none; border-radius: 6px; cursor: pointer;
            font-weight: bold; transition: all 0.3s; font-size: 0.9em;
        }
        .btn-primary { background: #3498db; color: white; }
        .btn-success { background: #27ae60; color: white; }
        .btn-danger { background: #e74c3c; color: white; }
        .btn-warning { background: #f39c12; color: white; }
        .btn-info { background: #17a2b8; color: white; }
        .btn:hover { opacity: 0.9; transform: scale(1.05); }
        
        .share-links { 
            margin-top: 15px; background: #fff3cd; padding: 15px; border-radius: 8px;
        }
        .share-link { 
            word-break: break-all; font-family: monospace; background: white;
            padding: 8px; border-radius: 4px; margin: 5px 0; border: 1px solid #ffeaa7;
            position: relative; font-size: 0.9em;
        }
        .copy-btn { 
            position: absolute; right: 5px; top: 5px; background: #3498db;
            color: white; border: none; border-radius: 3px; padding: 3px 8px;
            cursor: pointer; font-size: 0.8em; 
        }
        
        .status-badge { 
            position: absolute; top: 15px; right: 15px; padding: 5px 10px;
            border-radius: 15px; font-size: 0.8em; font-weight: bold; 
        }
        .status-active { background: #d4edda; color: #155724; }
        .status-expired { background: #f8d7da; color: #721c24; }
        .status-inactive { background: #e2e3e5; color: #383d41; }
        
        .modal { 
            display: none; position: fixed; top: 0; left: 0; width: 100%; height: 100%;
            background: rgba(0,0,0,0.5); z-index: 1000; align-items: center;
            justify-content: center; 
        }
        .modal-content { 
            background: white; padding: 30px; border-radius: 12px; width: 90%;
            max-width: 500px; max-height: 80vh; overflow-y: auto; 
        }
        .modal-header { 
            display: flex; justify-content: space-between; align-items: center;
            margin-bottom: 20px; border-bottom: 1px solid #dee2e6; padding-bottom: 15px;
        }
        .modal-title { font-size: 1.5em; font-weight: bold; color: #2c3e50; }
        .close { font-size: 1.5em; cursor: pointer; color: #6c757d; }
        .form-group { margin-bottom: 20px; }
        .form-label { 
            display: block; margin-bottom: 8px; font-weight: bold; color: #495057; 
        }
        .form-control { 
            width: 100%; padding: 10px; border: 1px solid #ced4da; border-radius: 6px;
            font-size: 1em; 
        }
        .time-options { 
            display: grid; grid-template-columns: repeat(auto-fit, minmax(100px, 1fr));
            gap: 10px; margin: 10px 0; 
        }
        .time-option { 
            padding: 10px; text-align: center; background: #f8f9fa;
            border: 1px solid #dee2e6; border-radius: 6px; cursor: pointer;
            transition: all 0.3s; 
        }
        .time-option:hover { background: #e9ecef; }
        .time-option.active { 
            background: #3498db; color: white; border-color: #3498db; 
        }
        
        .empty-state {
            text-align: center; padding: 50px; color: #6c757d;
        }
        .empty-state h3 { margin-bottom: 10px; }
    </style>
</head>
<body>
    <div class="header">
        <h1>多协议节点管理面板</h1>
        <div class="user-info">
            <span>欢迎, {{ session.username }}</span>
            <a href="/logout" class="logout-btn">退出</a>
        </div>
    </div>
    
    <div class="container">
        <div class="controls">
            <div class="control-buttons">
                <button class="btn btn-primary" onclick="showAddNodeModal()">
                    + 添加节点
                </button>
                <button class="btn btn-info" onclick="refreshNodes()">
                    🔄 刷新
                </button>
            </div>
        </div>
        
        <div class="node-grid" id="nodeGrid">
            {% if nodes %}
                {% for node in nodes %}
                <div class="node-card">
                    <div class="status-badge status-{{ node.status }}">
                        {% if node.status == 'active' %}活跃
                        {% elif node.status == 'expired' %}已过期
                        {% else %}未激活{% endif %}
                    </div>
                    
                    <div class="node-header">
                        <div class="node-name">{{ node.name }}</div>
                        <div class="node-protocol">{{ node.protocol }}</div>
                    </div>
                    
                    <div class="node-info">
                        <div>端口: {{ node.port }}</div>
                        <div>用户ID: {{ node.user_id[:8] }}...</div>
                        {% if node.user_expire %}
                        <div>到期时间: {{ node.user_expire[:16] }}</div>
                        <div>剩余天数: <span class="remaining-days">{{ node.remaining_days }} 天</span></div>
                        {% else %}
                        <div>未生成分享链接</div>
                        {% endif %}
                    </div>
                    
                    <div class="time-control">
                        <div class="btn-group">
                            <button class="btn btn-primary" onclick="generateLink({{ node.id }})">
                                生成链接
                            </button>
                            <button class="btn btn-success" onclick="addTime({{ node.id }})">
                                续期1个月
                            </button>
                            <button class="btn btn-warning" onclick="disableNode({{ node.id }})">
                                禁用
                            </button>
                            <button class="btn btn-danger" onclick="deleteNode({{ node.id }})">
                                删除
                            </button>
                        </div>
                    </div>
                    
                    {% if node.user_token %}
                    <div class="share-links">
                        <h4>分享链接:</h4>
                        <div id="links-{{ node.id }}">
                            <!-- 链接将通过JavaScript动态加载 -->
                        </div>
                    </div>
                    {% endif %}
                </div>
                {% endfor %}
            {% else %}
                <div class="empty-state">
                    <h3>暂无节点</h3>
                    <p>点击"添加节点"按钮创建您的第一个节点</p>
                </div>
            {% endif %}
        </div>
    </div>

    <!-- 添加节点模态框 -->
    <div class="modal" id="addNodeModal">
        <div class="modal-content">
            <div class="modal-header">
                <div class="modal-title">添加节点</div>
                <div class="close" onclick="hideAddNodeModal()">&times;</div>
            </div>
            <form id="addNodeForm">
                <div class="form-group">
                    <label class="form-label">节点名称</label>
                    <input type="text" class="form-control" name="name" placeholder="例如: 美国-VMess节点" required>
                </div>
                <div class="form-group">
                    <label class="form-label">协议类型</label>
                    <select class="form-control" name="protocol" required>
                        <option value="vmess">VMess</option>
                        <option value="vless">VLESS</option>
                        <option value="trojan">Trojan</option>
                        <option value="shadowsocks">Shadowsocks</option>
                        <option value="socks">SOCKS5</option>
                        <option value="http">HTTP</option>
                        <option value="dokodemo-door">Dokodemo-door</option>
                    </select>
                </div>
                <div class="form-group">
                    <label class="form-label">端口号</label>
                    <input type="number" class="form-control" name="port" placeholder="例如: 10000" min="10000" max="30000" required>
                    <small style="color: #6c757d;">端口范围: 10000-30000</small>
                </div>
                <div class="btn-group">
                    <button type="button" class="btn btn-danger" onclick="hideAddNodeModal()">取消</button>
                    <button type="submit" class="btn btn-success">添加节点</button>
                </div>
            </form>
        </div>
    </div>

    <!-- 生成链接模态框 -->
    <div class="modal" id="generateLinkModal">
        <div class="modal-content">
            <div class="modal-header">
                <div class="modal-title">生成分享链接</div>
                <div class="close" onclick="hideGenerateLinkModal()">&times;</div>
            </div>
            <div class="form-group">
                <label class="form-label">选择有效期</label>
                <div class="time-options">
                    <div class="time-option active" data-type="days" data-value="1">1天</div>
                    <div class="time-option" data-type="days" data-value="7">7天</div>
                    <div class="time-option" data-type="months" data-value="1">1个月</div>
                    <div class="time-option" data-type="months" data-value="3">3个月</div>
                    <div class="time-option" data-type="years" data-value="1">1年</div>
                </div>
            </div>
            <div class="btn-group">
                <button type="button" class="btn btn-danger" onclick="hideGenerateLinkModal()">取消</button>
                <button type="button" class="btn btn-success" onclick="confirmGenerateLink()">生成链接</button>
            </div>
        </div>
    </div>

    <script>
        let currentNodeId = null;
        let selectedDurationType = 'days';
        let selectedDurationValue = 1;

        // 模态框控制
        function showAddNodeModal() {
            document.getElementById('addNodeModal').style.display = 'flex';
        }
        function hideAddNodeModal() {
            document.getElementById('addNodeModal').style.display = 'none';
        }
        function showGenerateLinkModal(nodeId) {
            currentNodeId = nodeId;
            document.getElementById('generateLinkModal').style.display = 'flex';
        }
        function hideGenerateLinkModal() {
            document.getElementById('generateLinkModal').style.display = 'none';
        }

        // 刷新节点
        function refreshNodes() {
            location.reload();
        }

        // 时间选项选择
        document.querySelectorAll('.time-option').forEach(option => {
            option.addEventListener('click', function() {
                this.parentElement.querySelectorAll('.time-option').forEach(opt => {
                    opt.classList.remove('active');
                });
                this.classList.add('active');
                selectedDurationType = this.dataset.type;
                selectedDurationValue = this.dataset.value;
            });
        });

        // 添加节点
        document.getElementById('addNodeForm').addEventListener('submit', async function(e) {
            e.preventDefault();
            const formData = new FormData(this);
            const data = Object.fromEntries(formData.entries());
            
            try {
                const response = await fetch('/add_node', {
                    method: 'POST',
                    headers: {'Content-Type': 'application/json'},
                    body: JSON.stringify(data)
                });
                const result = await response.json();
                
                if (result.success) {
                    alert('节点添加成功！');
                    hideAddNodeModal();
                    location.reload();
                } else {
                    alert('添加失败: ' + result.message);
                }
            } catch (error) {
                alert('添加失败: ' + error);
            }
        });

        // 生成链接
        async function generateLink(nodeId) {
            showGenerateLinkModal(nodeId);
        }

        async function confirmGenerateLink() {
            try {
                const response = await fetch(`/generate_link/${currentNodeId}`, {
                    method: 'POST',
                    headers: {'Content-Type': 'application/json'},
                    body: JSON.stringify({ 
                        duration_type: selectedDurationType,
                        duration_value: selectedDurationValue
                    })
                });
                const data = await response.json();
                
                if (data.success) {
                    // 显示分享链接
                    const linkContent = document.getElementById(`links-${currentNodeId}`);
                    let linksHtml = '';
                    
                    for (const [protocol, link] of Object.entries(data.share_links)) {
                        linksHtml += `<div class="share-link">
                            ${link}
                            <button class="copy-btn" onclick="copyToClipboard('${link}')">复制</button>
                        </div>`;
                    }
                    
                    linkContent.innerHTML = linksHtml;
                    
                    alert('链接生成成功！');
                    hideGenerateLinkModal();
                    location.reload();
                } else {
                    alert('生成链接失败: ' + data.message);
                }
            } catch (error) {
                alert('生成链接失败: ' + error);
            }
        }

        // 续期
        async function addTime(nodeId) {
            if (confirm('确定要续期1个月吗？')) {
                try {
                    const response = await fetch(`/update_time/${nodeId}`, {
                        method: 'POST',
                        headers: {'Content-Type': 'application/json'},
                        body: JSON.stringify({ 
                            duration_type: 'months',
                            duration_value: 1
                        })
                    });
                    const data = await response.json();
                    
                    if (data.success) {
                        alert(`成功续期！新的过期时间: ${data.new_expire_time}`);
                        location.reload();
                    } else {
                        alert('续期失败: ' + data.message);
                    }
                } catch (error) {
                    alert('续期失败: ' + error);
                }
            }
        }

        // 禁用节点
        async function disableNode(nodeId) {
            if (confirm('确定要禁用这个节点吗？')) {
                try {
                    const response = await fetch(`/disable_node/${nodeId}`, {method: 'POST'});
                    const data = await response.json();
                    if (data.success) {
                        alert('节点已禁用');
                        location.reload();
                    } else {
                        alert('禁用失败: ' + data.message);
                    }
                } catch (error) {
                    alert('禁用失败: ' + error);
                }
            }
        }

        // 删除节点
        async function deleteNode(nodeId) {
            if (confirm('确定要删除这个节点吗？此操作不可恢复！')) {
                try {
                    const response = await fetch(`/delete_node/${nodeId}`, {method: 'POST'});
                    const data = await response.json();
                    if (data.success) {
                        alert('节点已删除');
                        location.reload();
                    } else {
                        alert('删除失败: ' + data.message);
                    }
                } catch (error) {
                    alert('删除失败: ' + error);
                }
            }
        }

        // 复制到剪贴板
        function copyToClipboard(text) {
            navigator.clipboard.writeText(text).then(function() {
                alert('链接已复制到剪贴板！');
            }, function(err) {
                // 降级方案
                const textArea = document.createElement("textarea");
                textArea.value = text;
                document.body.appendChild(textArea);
                textArea.select();
                document.execCommand('copy');
                document.body.removeChild(textArea);
                alert('链接已复制到剪贴板！');
            });
        }

        // 点击模态框外部关闭
        window.onclick = function(event) {
            const modals = document.querySelectorAll('.modal');
            modals.forEach(modal => {
                if (event.target === modal) {
                    modal.style.display = 'none';
                }
            });
        }
    </script>
</body>
</html>
EOF

    log_success "前端模板创建完成"
}

# 创建系统服务
create_systemd_service() {
    log_info "创建系统服务..."
    
    cat > /etc/systemd/system/xui-node-manager.service << EOF
[Unit]
Description=XUI Node Manager Web Application
After=network.target

[Service]
Type=simple
User=root
WorkingDirectory=/opt/xui-node-manager
Environment=PATH=/usr/bin
ExecStart=/usr/bin/python3 /opt/xui-node-manager/app.py
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable xui-node-manager
    
    log_success "系统服务创建完成"
}

# 创建Nginx反向代理（可选）
setup_nginx_proxy() {
    log_info "配置Nginx反向代理..."
    
    cat > /etc/nginx/sites-available/xui-node-manager << EOF
server {
    listen 80;
    server_name your-domain.com;
    
    location / {
        proxy_pass http://127.0.0.1:5000;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
}
EOF

    # 启用站点
    if [[ -f /etc/nginx/sites-available/xui-node-manager ]]; then
        ln -sf /etc/nginx/sites-available/xui-node-manager /etc/nginx/sites-enabled/
        systemctl restart nginx
        log_success "Nginx反向代理配置完成"
    else
        log_warning "Nginx配置跳过，请手动配置"
    fi
}

# 创建管理脚本
create_management_scripts() {
    log_info "创建管理脚本..."
    
    # 节点监控脚本
    cat > /opt/xui-node-manager/scripts/monitor_nodes.py << 'EOF'
#!/usr/bin/env python3
import sqlite3
import requests
from datetime import datetime

def check_expired_nodes():
    """检查过期节点"""
    conn = sqlite3.connect('/opt/xui-node-manager/nodes.db')
    
    # 查找已过期的节点
    expired_nodes = conn.execute('''
        SELECT n.id, n.name, n.port, ua.user_token 
        FROM nodes n 
        JOIN user_access ua ON n.id = ua.node_id 
        WHERE ua.expire_time < ?
    ''', (datetime.now().isoformat(),)).fetchall()
    
    for node in expired_nodes:
        print(f"节点已过期: {node[1]} (端口: {node[2]})")
        # 这里可以添加自动禁用逻辑
    
    conn.close()

if __name__ == '__main__':
    check_expired_nodes()
EOF

    chmod +x /opt/xui-node-manager/scripts/monitor_nodes.py
    
    # 备份脚本
    cat > /opt/xui-node-manager/scripts/backup.sh << 'EOF'
#!/bin/bash
# 备份脚本
BACKUP_DIR="/opt/xui-node-manager/backups"
DATE=$(date +%Y%m%d_%H%M%S)

mkdir -p $BACKUP_DIR

# 备份数据库
cp /opt/xui-node-manager/nodes.db $BACKUP_DIR/nodes_$DATE.db

# 备份x-ui配置
systemctl stop x-ui
tar -czf $BACKUP_DIR/xui_config_$DATE.tar.gz /etc/x-ui/
systemctl start x-ui

echo "备份完成: $BACKUP_DIR"
EOF

    chmod +x /opt/xui-node-manager/scripts/backup.sh
    
    log_success "管理脚本创建完成"
}

# 显示完成信息
show_completion_info() {
    log_success "=== 部署完成 ==="
    log_info "管理面板访问地址: http://你的服务器IP:5000"
    log_info "x-ui面板访问地址: http://你的服务器IP:54321"
    log_info "x-ui默认用户名: admin, 密码: admin"
    log_info ""
    log_info "支持协议: VMess, VLESS, Trojan, Shadowsocks, SOCKS, HTTP, Dokodemo-door"
    log_info "节点端口范围: 10000-30000"
    log_info ""
    log_info "下一步操作:"
    log_info "1. 启动管理面板: systemctl start xui-node-manager"
    log_info "2. 访问x-ui面板修改默认密码"
    log_info "3. 通过管理面板添加节点"
    log_info "4. 设置定时任务监控节点状态"
    log_info ""
    log_warning "安全提醒: 请立即修改x-ui和管理面板的默认密码!"
}

# 设置定时任务
setup_cron_jobs() {
    log_info "设置定时任务..."
    
    # 每天检查过期节点
    (crontab -l 2>/dev/null; echo "0 0 * * * /usr/bin/python3 /opt/xui-node-manager/scripts/monitor_nodes.py") | crontab -
    
    # 每周备份
    (crontab -l 2>/dev/null; echo "0 2 * * 0 /bin/bash /opt/xui-node-manager/scripts/backup.sh") | crontab -
    
    log_success "定时任务设置完成"
}

# 主函数
main() {
    log_info "开始部署多协议节点管理面板..."
    
    check_root
    check_system
    install_dependencies
    setup_firewall
    create_directories
    install_xui
    create_app
    create_templates
    create_systemd_service
    create_management_scripts
    setup_nginx_proxy
    setup_cron_jobs
    
    # 初始化数据库
    cd /opt/xui-node-manager
    python3 -c "
from app import init_db
init_db()
print('数据库初始化完成')
"
    
    # 启动服务
    systemctl start xui-node-manager
    
    show_completion_info
}

# 执行主函数
main