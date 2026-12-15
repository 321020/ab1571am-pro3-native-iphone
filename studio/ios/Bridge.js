// Only injected into the app's bundled document. Bluetooth operations require
// a selection in the native picker. No native URL, file, or command interface.
(() => {
  "use strict";
  const handler = window.webkit?.messageHandlers?.studioBLE;
  if (!handler || window.top !== window) return;
  window.heliousNative = true;
  let current;
  const invoke = (op, args = {}) => handler.postMessage({op, ...args});
  function uuid(s) {
    const v = String(s).toLowerCase();
    return v.startsWith("0000") && v.endsWith("-0000-1000-8000-00805f9b34fb") ? v.slice(4,8) : v;
  }
  class Characteristic extends EventTarget {
    constructor(device,name) {
      super();
      this.device = device;
      this.uuid = name;
      this.properties = {write:true,notify:true};
    }
    async startNotifications() {
      await invoke("subscribe",{id:this.device.id,key:this.uuid});
      return this;
    }
    async stopNotifications() {
      if (this.device.gatt.connected) await invoke("unsubscribe",{id:this.device.id,key:this.uuid});
      return this;
    }
    async writeValueWithResponse(data) {
      const bytes=ArrayBuffer.isView(data)?new Uint8Array(data.buffer,data.byteOffset,data.byteLength):new Uint8Array(data);
      if (!this.device.gatt.connected) throw Error("Bluetooth disconnected");
      try {
        return await invoke("write",{id:this.device.id,key:this.uuid,bytes:btoa(String.fromCharCode(...bytes))});
      } catch(error) {
        // A partial native write must never trigger the browser transport's small-packet retry.
        this.device.lost();
        throw error;
      }
    }
    async writeValueWithoutResponse(data) {return this.writeValueWithResponse(data)}
    async writeValue(data) {return this.writeValueWithResponse(data)}
  }
  async function requestDevice(){
    if (navigator.userActivation && !navigator.userActivation.isActive)
      throw new DOMException("Use the Connect button.","NotAllowedError");
    let selected;
    try { selected=await invoke("pick"); } catch(e) {
      if(String(e).includes("cancelled"))throw new DOMException("Cancelled","NotFoundError");
      throw e;
    }
    const device=Object.assign(new EventTarget(),{id:selected.id,name:selected.name,chars:new Map()});
    device.lost=()=>{
      if (!device.gatt.connected)return;
      device.gatt.connected=false;
      device.dispatchEvent(new Event("gattserverdisconnected"));
    };
    device.gatt={
      connected:false,
      async connect(){
        const service=await invoke("connect",{id:device.id});
        this.available=service;
        this.connected=true;
        return this;
      },
      async getPrimaryService(id){
        if (!this.connected || uuid(id)!==this.available.service)throw Error("Service unavailable");
        const allowed=this.available.keys;
        return {async getCharacteristic(name){
          const k=uuid(name);
          if(!allowed.includes(k))throw Error("Characteristic unavailable");
          if(!device.chars.has(k))device.chars.set(k,new Characteristic(device,k));
          return device.chars.get(k);
        }};
      },
      disconnect(){
        device.lost();
        invoke("close",{id:device.id}).catch(()=>{});
      }
    };
    current=device;
    return device;
  }
  window.heliousNotify=(id,key,encoded)=>{
    if(!current||current.id!==id)return;
    if(!key){current.lost();return}
    const c=current.chars.get(key);
    if(!c||!current.gatt.connected)return;
    const bytes=Uint8Array.from(atob(encoded),s=>s.charCodeAt(0));
    c.value=new DataView(bytes.buffer);
    c.dispatchEvent(new Event("characteristicvaluechanged"));
  };
  // A local file export is explicitly shared using the iOS share sheet.
  document.addEventListener("click",e=>{
    const a=e.target?.closest?.("a[download]");
    if(!a||!a.href.startsWith("blob:"))return;
    e.preventDefault();
    fetch(a.href).then(r=>r.blob()).then(blob=>{
      if(blob.size>20*1024*1024)throw Error("File too large");
      const reader=new FileReader();
      reader.onload=()=>invoke("share",{name:a.download,bytes:String(reader.result).split(",")[1]}).catch(()=>{});
      reader.readAsDataURL(blob);
    }).catch(()=>{});
  },true);
  const api=new EventTarget();
  api.requestDevice=requestDevice;
  api.getAvailability=async()=>true;
  Object.defineProperty(navigator,"bluetooth",{value:api,configurable:false});
})();
