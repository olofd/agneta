const { contextBridge, ipcRenderer } = require('electron');

contextBridge.exposeInMainWorld('projectChat', {
  state: () => ipcRenderer.invoke('chat:state'),
  agnetas: () => ipcRenderer.invoke('chat:agnetas'),
  use: (id) => ipcRenderer.invoke('chat:use', id),
  connect: () => ipcRenderer.invoke('chat:connect'),
  answer: (choice) => ipcRenderer.invoke('chat:answer', choice),
  openInstallPage: () => ipcRenderer.invoke('chat:openInstallPage'),
  copyHomebrew: () => ipcRenderer.invoke('chat:copyHomebrew'),
  previewImage: (bytes) => ipcRenderer.invoke('chat:previewImage', bytes),
  send: (value) => ipcRenderer.invoke('chat:send', value),
  stop: () => ipcRenderer.invoke('chat:stop'),
  newChat: () => ipcRenderer.invoke('chat:newChat'),
  choose: (choice) => ipcRenderer.invoke('chat:choose', choice),
  configure: (settings) => ipcRenderer.invoke('chat:configure', settings),
  disconnect: () => ipcRenderer.invoke('chat:disconnect'),
  save: () => ipcRenderer.invoke('chat:save'),
  dismiss: () => ipcRenderer.invoke('chat:dismiss'),
  onReplyText(listener) {
    ipcRenderer.on('chat:reply-text', (_event, append) => listener(append));
  },
  onChange(listener) {
    ipcRenderer.on('chat:state-changed', (_event, state) => listener(state));
  }
});
