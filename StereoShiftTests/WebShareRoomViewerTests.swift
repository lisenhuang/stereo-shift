import Photos
import UIKit
import WebKit
import XCTest
@testable import StereoShift

@MainActor
final class WebShareRoomViewerTests: XCTestCase {
    func testBrowseAndSwitchModesWithoutClosingTheRoomSession() async throws {
        // Supply only the headset and network interfaces. The production page handles its own
        // events, pagination, image decoding, controller ray math, WebGL and stereo rendering.
        let fixture = """
        window.roomOK = false;
        window.XRMediaBinding = class {};
        window.grantLayers = true;
        window.requests = [];
        const xr = new EventTarget();
        xr.isSessionSupported = async mode => roomOK && mode === 'immersive-ar';
        xr.requestSession = async (mode, init) => {
          if (!roomOK) throw new DOMException('AR unavailable', 'NotSupportedError');
          if (init.requiredFeatures?.length || init.optionalFeatures?.join() !== 'layers') throw new Error('Video layers must be optional');
          if (!['immersive-ar','immersive-vr'].includes(mode)) throw new Error('Expected immersive mode');
          requests.push(mode);
          const session = new EventTarget();
          Object.assign(session, { environmentBlendMode: mode === 'immersive-vr' ? 'opaque' : 'alpha-blend', inputSources: [], renderState: {},
            enabledFeatures: grantLayers ? ['viewer','local','layers'] : ['viewer','local'],
            updateRenderState(value) {
              if (grantLayers && ('baseLayer' in value || !value.layers?.every(layer=>!(layer instanceof XRWebGLLayer))))
                throw new DOMException('Cannot use baseLayer with layers feature requested','NotSupportedError');
              if (!grantLayers && value.layers) throw new Error('Layers feature unavailable');
              this.renderState = value;
            }, async requestReferenceSpace(type) { if (type !== 'local') throw new Error('Unexpected play-area request'); return {}; },
            requestAnimationFrame() {}, end() { this.dispatchEvent(new Event('end')); return Promise.resolve(); } });
          return session;
        };
        Object.defineProperty(navigator, 'xr', {value: xr, configurable: true});
        window.XRWebGLLayer = class {
          constructor(session, gl, options) { this.framebuffer = null; this.scale = options.framebufferScaleFactor; window.alphaLayer = options.alpha; }
          getViewport(view) { return {x: view.eye === 'left' ? 0 : 150, y: 0, width: 150, height: 150}; }
        };
        window.XRWebGLBinding = class {
          constructor(session, gl) { this.gl = gl; }
          createProjectionLayer(options) {
            const gl=this.gl, colorTexture=gl.createTexture();
            if(options.textureType!=='texture' || options.colorFormat!==gl.RGBA) throw new Error('Expected RGBA projection');
            gl.bindTexture(gl.TEXTURE_2D,colorTexture);
            gl.texImage2D(gl.TEXTURE_2D,0,gl.RGBA,300,150,0,gl.RGBA,gl.UNSIGNED_BYTE,null);
            gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MIN_FILTER,gl.LINEAR);
            return {colorTexture,set blendTextureSourceAlpha(value){window.alphaLayer=value;}};
          }
          getViewSubImage(layer,view) {
            return {colorTexture:layer.colorTexture,viewport:{x:view.eye==='left'?0:150,y:0,width:150,height:150}};
          }
        };
        WebGLRenderingContext.prototype.makeXRCompatible = async () => {};
        if (window.WebGL2RenderingContext) WebGL2RenderingContext.prototype.makeXRCompatible = async () => {};
        const pic = document.createElement('canvas'); pic.width = 64; pic.height = 32;
        const ctx = pic.getContext('2d');
        ctx.fillStyle = 'red'; ctx.fillRect(0,0,32,32); ctx.fillStyle = 'blue'; ctx.fillRect(32,0,32,32);
        const media = [1,2,3].map(i => ({id:'Photo '+i, type:'image', mediaPath:pic.toDataURL()+'#'+i, thumbnailPath:pic.toDataURL()}));
        media.splice(1,0,{id:'Video',type:'video',mediaPath:'/test.mp4',thumbnailPath:pic.toDataURL()});
        window.fetch = async path => {
          const url = new URL(path, location.href);
          const kind = url.searchParams.get('kind');
          const items = media.filter(m => !kind || m.type === kind);
          const offset = Number(url.searchParams.get('offset') || 0);
          return new Response(JSON.stringify({items:items.slice(offset,offset+2),hasMore:offset+2<items.length}));
        };
        """
        let web = try await openViewer(photos: false, fixture: fixture)
        defer { web.removeFromSuperview() }
        var cameraPreview = ""
        if let name = ProcessInfo.processInfo.environment["STEREOSHIFT_TEST_CAMERA_FILENAME"] {
            let shares = PhotoWebShare(depthEstimator: DepthEstimator(), strength: 0.8, options: Stereo3DOptions())
            let assets = shares.page(offset: 0, limit: 100).items
            let asset = try XCTUnwrap(assets.compactMap { item -> PHAsset? in
                guard let uuid = UUID(uuidString: (item.mediaPath as NSString).lastPathComponent) else { return nil }
                return shares.item(uuid)
            }.first { asset in PHAssetResource.assetResources(for: asset).contains { $0.originalFilename == name } },
                "Camera fixture \(name) missing from \(assets.count) visible Photos assets (authorization \(PHPhotoLibrary.authorizationStatus(for: .readWrite).rawValue))")
            let response = try await shares.response(for: asset, thumbnail: false)
            var bytes = Data()
            while response.body.remaining > 0 { bytes.append(try response.body.read()) }
            cameraPreview = bytes.base64EncodedString()
        }
        let result = try await web.callAsyncJavaScript("""
            async function wait(check, label) {
              for (let i=0;i<120;i++) { if (check()) return; await new Promise(r=>setTimeout(r,30)); }
              throw new Error(label);
            }
            function selectKind(kind) { filter.value=kind; filter.dispatchEvent(new Event('change')); }
            selectKind('video');
            await wait(()=>grid.children.length===1 && grid.innerText.includes('Video'), 'video filter');
            selectKind('image');
            await wait(()=>grid.children.length===2 && !grid.innerText.includes('Video'), 'photo filter');
            grid.firstElementChild.click();
            await wait(()=>previewReady, 'first image');
            arButton.click();
            await wait(()=>dialogBackdrop.classList.contains('show'), 'headset guidance');
            if (requests.length) throw new Error('Requested unsupported headset mode');
            dialogCloseButton.click();
            nextButton.click();
            await wait(()=>previewReady && viewerTitle.textContent==='Photo 2', 'side-by-side next');
            nextButton.click();
            await wait(()=>previewReady && viewerTitle.textContent==='Photo 3', 'next page');
            if (!nextButton.disabled) throw new Error('last item');
            previousButton.click();
            await wait(()=>previewReady && viewerTitle.textContent==='Photo 2', 'previous');
            window.roomOK=true; navigator.xr.dispatchEvent(new Event('devicechange'));
            arButton.click();
            await wait(()=>xrRuntime.mediaElement, 'start room: '+dialogMessage.textContent);
            const session=xrRuntime.session, gl=xrRuntime.gl;
            const identity=mat4Scale(1,1,1);
            const views=['left','right'].map(eye=>({eye,transform:{inverse:{matrix:identity}},projectionMatrix:mat4Scale(.55,.55,.1)}));
            const frame={session,getViewerPose:()=>({views})};
            onXRFrame(0,frame);
            function pixel(x,y) {const p=new Uint8Array(4); gl.readPixels(x,y,1,1,gl.RGBA,gl.UNSIGNED_BYTE,p);return p;}
            if (!window.alphaLayer || pixel(0,149)[3]!==0 || pixel(75,75)[0]<200 || pixel(225,75)[2]<200)
              throw new Error('transparent room or separate stereo eyes');
            if(cameraPreview) {
              const camera=new Image(); camera.src='data:image/jpeg;base64,'+cameraPreview;
              await camera.decode();
              presentXRMedia(camera,'image'); onXRFrame(2,frame);
              let varied=0, disparity=0;
              const corner=pixel(65,65);
              for(let x=64;x<90;x+=2) for(let y=64;y<90;y+=2) {
                const left=pixel(x,y),right=pixel(150+x,y);
                if(Math.abs(left[0]-corner[0])>8) varied++;
                if(Math.abs(left[0]-right[0])+Math.abs(left[1]-right[1])+Math.abs(left[2]-right[2])>6) disparity++;
              }
              if(varied<3 || disparity<3) throw new Error('Camera preview lacks visible stereo content');
              presentXRMedia(viewerBody.querySelector('img'),'image');
            }
            const triggerSource={targetRaySpace:{}};
            function trigger(type,x,y) {
              const event=new Event(type);
              const matrix=mat4Translation(x,y,0);
              Object.assign(event,{frame:{session,getPose:()=>({transform:{matrix}})},inputSource:triggerSource});
              session.dispatchEvent(event);
            }
            const stage=document.querySelector('.viewer-stage').getBoundingClientRect();
            if(previousButton.getBoundingClientRect().top<stage.bottom || nextButton.getBoundingClientRect().top<stage.bottom)
              throw new Error('Browser navigation covers the media');
            for(const zoom of [.55,1,1.6]) {
              xrRuntime.zoom=zoom;
              onXRFrame(4,frame);
              const bottom=-xrRuntime.mediaHeight*zoom/2;
              const gapRow=Math.round(75*(1+.55*(bottom-.09)));
              const mediaRow=Math.round(75*(1+.55*(bottom+.05)));
              for(const x of [75,225]) {
                if(pixel(x,gapRow)[3]!==0 || !pixel(x,mediaRow)[3]) throw new Error('Missing transparent gap at zoom '+zoom);
              }
            }
            xrRuntime.zoom=1;
            const rayMatrix=mat4Translation(0,0,0);
            session.inputSources=[{handedness:'right',targetRayMode:'tracked-pointer',targetRaySpace:{}}];
            frame.getPose=()=>({transform:{matrix:rayMatrix}});
            onXRFrame(5,frame);
            function seesPointer(cx) {
              for(let x=cx-2;x<=cx+2;x++) for(let y=73;y<=77;y++) {
                const p=pixel(x,y); if(p[1]>170 && p[2]>190 && p[0]<100) return true;
              }
              return false;
            }
            if(!seesPointer(75)||!seesPointer(225)) throw new Error('Controller ray missing from an eye');
            // Count texture writes as headset display ticks outnumber decoded video frames.
            const uploads={full:0,sub:0,bindTexture(){},texImage2D(){this.full++},texSubImage2D(){this.sub++}};
            const movie={videoWidth:64,videoHeight:32,readyState:4,currentTime:0,paused:false,
              getVideoPlaybackQuality:()=>({totalVideoFrames:1+Math.floor(movie.currentTime*24)})};
            for(let tick=0;tick<90;tick++) {movie.currentTime=tick/90;uploadDecodedVideo(uploads,movie,1000*tick/90);}
            if(uploads.full!==24 || uploads.sub!==0) throw new Error('Repeated upload: '+JSON.stringify(uploads));
            for(let tick=90;tick<110;tick++) uploadDecodedVideo(uploads,movie,1000*tick/90);
            if(uploads.full!==24) throw new Error('An unchanged video was uploaded again');
            let callback, cancelled;
            movie.requestVideoFrameCallback=fn=>{callback=fn;return 17;};
            movie.cancelVideoFrameCallback=id=>{cancelled=id;};
            xrRuntime.mediaElement=movie;
            trackDecodedFrames(movie);
            for(let tick=0;tick<24;tick++) {
              movie.currentTime=2+tick/24;
              callback(2000+tick*1000/24,{presentedFrames:100+tick});
              uploadDecodedVideo(uploads,movie,2000+tick*1000/24);
            }
            if(uploads.full!==48) throw new Error('Missed decoded frames');
            for(let tick=0;tick<90;tick++) {
              movie.currentTime=3+tick/90;
              uploadDecodedVideo(uploads,movie,3000+tick*1000/90);
            }
            if(uploads.full<67 || uploads.full>78) throw new Error('Stalled frame notification fallback: '+uploads.full);
            releaseXRMedia();
            callback(4100,{presentedFrames:150});
            if(cancelled!==17 || xrRuntime.presentedFrames!==null) throw new Error('Stale video frame callback');
            xrRuntime.videoFrame=null;
            window.XRRigidTransform=class {constructor(position){this.position=position;}};
            let destroyed=false;
            window.XRMediaBinding=class {createQuadLayer(element, init){return {...init,destroy(){destroyed=true;}};}};
            const mediaVideo=document.createElement('video');
            let paused=true, clock=10;
            Object.defineProperties(mediaVideo,{
              duration:{value:120}, paused:{get:()=>paused}, currentTime:{get:()=>clock,set:v=>clock=v},
              videoWidth:{value:2560},videoHeight:{value:720}
            });
            mediaVideo.play=()=>{paused=false;return Promise.resolve();};
            mediaVideo.pause=()=>{paused=true;};
            presentXRMedia(mediaVideo,'video');
            if(xrRuntime.videoLayer || session.renderState.layers.length!==1 || session.renderState.layers[0]!==xrRuntime.glLayer)
              throw new Error('AR gallery video and controls must share a projection');
            const controlPoint=(px,py)=>[(px/512-.5)*panel.width,toolbarCenterY()+(.5-py/160)*panelHeight];
            const seekPoint=f=>controlPoint(railStart+f*(railEnd-railStart),51);
            for(const zoom of [.55,1,2.8]) {
              xrRuntime.zoom=zoom;
              for (const [type,element,aspect] of [
                ['image',{naturalWidth:120,naturalHeight:160},.375],
                ['image',{naturalWidth:4000,naturalHeight:500},4],
                ['video',{videoWidth:5120,videoHeight:1440},16/9],
                ['video',{videoWidth:512,videoHeight:144},16/9]]) {
                sizeXRMedia(gl,element,type);
                if(xrRuntime.zoom!==zoom || xrRuntime.mediaHeight!==2 || Math.abs(xrRuntime.mediaWidth-2*aspect)>.001)
                  throw new Error('Item dimensions changed the selected display height or aspect');
              }
              sizeXRMedia(gl,mediaVideo,'video');
              if(toolbarCenterY()+panelHeight/2 > -xrRuntime.mediaHeight*zoom/2-.15) throw new Error('Video controls overlap');
              trigger('select',0,0);
              if(paused) throw new Error('Video surface did not play');
              trigger('select',...controlPoint(54,34));
              if(!paused) throw new Error('Pause button missed');
            }
            trigger('select',...seekPoint(.25));
            if(Math.abs(clock-30)>.01 || !paused) throw new Error('Paused gallery seek failed');
            trigger('select',0,0);
            trigger('select',0,0);
            if(!paused) throw new Error('Video surface did not toggle');
            let seeks=[];
            livePlayback={video:mediaVideo,duration:240,position:40,seek:t=>seeks.push(t)};
            trigger('selectstart',...seekPoint(.25));
            frame.getPose=()=>({transform:{matrix:mat4Translation(...seekPoint(.75),0)}});
            session.inputSources=[triggerSource];
            onXRFrame(7,frame);
            if(seeks.length || Math.abs(xrRuntime.scrub.fraction-.75)>.001) throw new Error('Drag restarted the live stream');
            trigger('select',...seekPoint(.75));
            trigger('selectend',...seekPoint(.75));
            if(seeks.length!==1 || Math.abs(seeks[0]-180)>.01 || !paused) throw new Error('Live seek did not commit once');
            trigger('selectstart',...seekPoint(.5));
            trigger('selectend',...seekPoint(.5));
            if(xrRuntime.scrub || seeks.length!==1) throw new Error('Cancelled drag changed playback');
            livePlayback=null;
            xrRuntime.zoom=1;
            releaseXRMedia();
            if(destroyed || session.renderState.layers?.length!==1 || session.renderState.layers[0]!==xrRuntime.glLayer)
              throw new Error('AR gallery video used a separate media layer');
            for(const view of views) view.requestViewportScale=s=>{view.scale=s;};
            mediaVideo.dataset.live='true';
            presentXRMedia(mediaVideo,'video');
            if(xrRuntime.videoLayer || xrRuntime.mediaElement!==mediaVideo || session.renderState.layers.length!==1)
              throw new Error('Live video left the decoded-frame renderer');
            onXRFrame(8,frame);
            if(views.some(v=>v.scale!==.75)) throw new Error('Full-size headset buffer used for live video');
            releaseXRMedia();
            presentXRMedia(viewerBody.querySelector('img'),'image');
            onXRFrame(9,frame);
            if(views.some(v=>v.scale!==1)) throw new Error('Photo viewport scale was not restored');
            session.inputSources=[{handedness:'right',gamepad:{axes:[0,0,1,0],buttons:[]}}];
            onXRFrame(20,frame);
            await wait(()=>previewReady && viewerTitle.textContent==='Photo 3', 'controller next');
            onXRFrame(40,frame);
            const select = x => trigger('select', x, toolbarCenterY() + panelHeight / 2 - .16);
            select(-.72);
            await wait(()=>previewReady && viewerTitle.textContent==='Photo 2', 'controller previous button');
            if(xrRuntime.session!==session || requests.join(',')!=='immersive-ar') throw new Error('unexpected room transition');
            select(0);
            await wait(()=>!xrRuntime.session && sbsButton.getAttribute('aria-pressed')==='true', 'return to side by side');
            window.grantLayers=false;
            arButton.click();
            await wait(()=>xrRuntime.mediaElement,'room without optional layers');
            if(xrRuntime.projectionBinding || xrRuntime.session.renderState.baseLayer!==xrRuntime.glLayer)
              throw new Error('Missing core passthrough fallback');
            const baseSession=xrRuntime.session;
            presentXRMedia(mediaVideo,'video');
            if(xrRuntime.glLayer.scale!==.75 || baseSession.renderState.baseLayer!==xrRuntime.glLayer)
              throw new Error('Live video did not resize the core headset framebuffer');
            releaseXRMedia();
            presentXRMedia(viewerBody.querySelector('img'),'image');
            if(xrRuntime.glLayer.scale!==1 || xrRuntime.session!==baseSession) throw new Error('Photo resolution did not recover');
            vrButton.click();
            await wait(()=>xrRuntime.mode==='immersive-vr' && xrRuntime.mediaElement,'switch to opaque VR');
            if (requests.at(-1)!=='immersive-vr' || xrRuntime.session===baseSession ||
                arButton.getAttribute('aria-pressed')!=='false' || vrButton.getAttribute('aria-pressed')!=='true')
              throw new Error('Wrong immersive mode');
            onXRFrame(50,{session:xrRuntime.session,getViewerPose:()=>({views})});
            const vrGL=xrRuntime.gl, eyePixel=new Uint8Array(4);
            for(const [x,channel] of [[75,0],[225,2]]) {
              vrGL.readPixels(x,75,1,1,vrGL.RGBA,vrGL.UNSIGNED_BYTE,eyePixel);
              if(eyePixel[channel]<200) throw new Error('Incorrect VR eye at '+x);
            }
            await xrRuntime.session.end();
            if(vrButton.getAttribute('aria-pressed')!=='false' || sbsButton.getAttribute('aria-pressed')!=='true')
              throw new Error('VR exit did not restore side by side');
            return viewerTitle.textContent;
            """, arguments: ["cameraPreview": cameraPreview], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? String, "Photo 2")
    }

    func testStereoWindowDrawsEachEyeAndKeepsBrowserPlaybackControls() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "live-preview-sbs", withExtension: "mp4"))
        let movie = try Data(contentsOf: url).base64EncodedString()
        let web = try await openViewer(photos: false, fixture: """
            window.requested = [];
            window.windowSupported = true;
            const xr = {async requestSession(mode, init) {
              requested.push(mode);
              if(mode!=='inline' || init.requiredFeatures?.join()!=='inline-stereo' || init.optionalFeatures)
                throw new Error('Unexpected session or tracking request');
              if(!window.windowSupported) throw new DOMException('unsupported','NotSupportedError');
              const s=new EventTarget();
              return Object.assign(s, {environmentBlendMode:'opaque',inputSources:[],
                updateRenderState(value){this.renderState=value;},
                async requestReferenceSpace(kind){if(kind!=='viewer')throw new Error('Tracking requested');return {};},
                requestAnimationFrame(){}, async end(){this.dispatchEvent(new Event('end'));}
              });
            }};
            Object.defineProperty(navigator,'xr',{value:xr,configurable:true});
            window.XRWebGLLayer=class {
              constructor(session,gl){ this.gl=gl; this.framebuffer=null; }
              getViewport(view){ const w=this.gl.drawingBufferWidth/2; return {x:view.eye==='right'?w:0,y:0,width:w,height:this.gl.drawingBufferHeight}; }
            };
            const art=document.createElement('canvas'); art.width=120; art.height=60;
            const ctx=art.getContext('2d');ctx.fillStyle='red';ctx.fillRect(0,0,60,60);ctx.fillStyle='blue';ctx.fillRect(60,0,60,60);
            const pic=art.toDataURL();
            const items=[{id:'Still',type:'image',mediaPath:pic,thumbnailPath:pic},
              {id:'Movie',type:'video',mediaPath:'data:video/mp4;base64,\(movie)',thumbnailPath:pic}];
            window.fetch=async()=>new Response(JSON.stringify({items,hasMore:false}));
            """)
        defer { web.removeFromSuperview() }
        let checked = try await web.callAsyncJavaScript("""
            async function wait(check,label) {
              for(let i=0;i<180;i++){if(check())return;await new Promise(r=>setTimeout(r,25));}
              throw new Error(label+' '+dialogMessage.textContent);
            }
            const render=(eyes)=>onXRFrame(20,{session:xrRuntime.session,getViewerPose:()=>({views:eyes.map(eye=>({eye}))})});
            grid.firstElementChild.click();
            await wait(()=>previewReady,'photo');
            windowButton.click();
            await wait(()=>xrRuntime.mediaElement,'inline session');
            const {gl,canvas,session}=xrRuntime;
            render(['right','left']);
            if(!canvas.isConnected || !canvas.classList.contains('presenting') || arButton.getAttribute('aria-pressed')!=='false')
              throw new Error('Window canvas did not present');
            function pixel(fraction){const out=new Uint8Array(4);gl.readPixels(Math.floor(gl.drawingBufferWidth*fraction),
              Math.floor(gl.drawingBufferHeight/2),1,1,gl.RGBA,gl.UNSIGNED_BYTE,out);return out;}
            if(pixel(.25)[0]<200 || pixel(.75)[2]<200)throw new Error('Incorrect stereo routing');
            nextButton.click();
            await wait(()=>previewReady && xrRuntime.sourceType==='video','movie');
            if(xrRuntime.session!==session || directControls.hidden)throw new Error('Lost session or player controls');
            const video=previewVideoElement;
            video.pause();
            directSeek.value=.5;directSeek.dispatchEvent(new Event('change'));
            await wait(()=>!video.seeking && Math.abs(video.currentTime-.5)<.1,'window seek');
            if(!video.paused)throw new Error('Seek resumed paused movie');
            render(['left','right']);
            sbsButton.click();
            if(canvas.isConnected || xrRuntime.session || previewVideoElement!==video || !directControls.hidden)
              throw new Error('Exiting window disturbed playback');
            windowButton.click();await wait(()=>xrRuntime.session,'second session');
            render(['none']);
            if(xrRuntime.session || !dialogBackdrop.classList.contains('show'))throw new Error('Mono session presented as stereo');
            dialogCloseButton.click();
            window.windowSupported=false;
            windowButton.click();
            await wait(()=>dialogBackdrop.classList.contains('show'),'unavailable window guidance');
            if(!dialogMessage.textContent.includes('inline stereo'))throw new Error('Missing unsupported explanation');
            const requestsBeforeClose=requested.length;
            dialogCloseButton.click();
            window.windowSupported=true;
            windowButton.click();closeViewer();
            await new Promise(r=>setTimeout(r,100));
            return requestsBeforeClose===3 && requested.every(mode=>mode==='inline') &&
              !xrRuntime.session && !document.querySelector('.window-stereo') && !state.activeItem;
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(checked as? Bool, true)
    }

    func testGalleryReflectsPhotosOptInWithoutInterruptingTheViewer() async throws {
        let web = try await openViewer(photos: false, fixture: """
            const canvas = document.createElement('canvas');
            const image = canvas.toDataURL();
            const items = [1,2].map(n => ({id:String(n), type:'image', mediaPath:image, thumbnailPath:image}));
            window.offersPhotos = false;
            const fetchImage = window.fetch.bind(window);
            window.fetch = async (path, options) => {
              if (path.startsWith('data:')) return fetchImage(path, options);
              if (path === '/api/photos-access') return new Response(null, {status: offersPhotos ? 200 : 204});
              return new Response(JSON.stringify({items, hasMore:false, offersPhotos}));
            };
            """)
        defer { web.removeFromSuperview() }
        let checked = try await web.callAsyncJavaScript("""
            if (!sourceNav.hidden || getComputedStyle(sourceNav).display !== 'none') return false;
            grid.firstElementChild.click();
            for (let n=0; n<100 && !previewReady; n++) await new Promise(resolve => setTimeout(resolve,30));
            const image = viewerBody.querySelector('img');
            if (!previewReady || !image) return false;
            window.offersPhotos = true;
            await refreshPhotoAccess();
            if (sourceNav.hidden || getComputedStyle(sourceNav).display === 'none') return false;
            window.offersPhotos = false;
            await refreshPhotoAccess();
            return sourceNav.hidden && state.activeItem?.id === '1' && viewerBody.querySelector('img') === image;
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(checked as? Bool, true)
    }

    func testSystemPhotoRetriesBusyRequestsAndRecoversAfterManualRetry() async throws {
        let fixture = """
        const canvas = document.createElement('canvas'); canvas.width=64; canvas.height=32;
        const picture = new Promise(resolve => canvas.toBlob(resolve,'image/jpeg'));
        const items = [1,2].map(i=>({id:'Photo '+i, type:'image', mediaPath:'/photos/media/'+i, thumbnailPath:canvas.toDataURL()}));
        window.attempts = 0;
        window.allowSecond = false;
        window.selectionVersion = '1';
        window.canViewSecond = true;
        window.fetch = async (path,options) => {
          const url = new URL(path,location.href);
          if (url.pathname === '/api/items') return new Response(JSON.stringify({items:canViewSecond ? items : items.slice(0,1),hasMore:false,photos:true,photoAccessVersion:selectionVersion}));
          if (url.pathname === '/api/photos-access') return new Response(selectionVersion);
          if (options?.method === 'HEAD') return new Response(null,{status:canViewSecond ? 200 : 404});
          if (url.pathname.endsWith('/1')) {
            window.attempts++;
            if (attempts===1) return new Response(null,{status:503});
            if (attempts===2 || url.searchParams.get('preview')!=='compact') return new Response('incomplete image',{headers:{'Content-Type':'image/jpeg'}});
          }
          if (url.pathname.endsWith('/2') && !window.allowSecond) return new Response(null,{status:422});
          return new Response(await picture);
        };
        """
        let web = try await openViewer(photos: true, fixture: fixture)
        defer { web.removeFromSuperview() }
        let result = try await web.callAsyncJavaScript("""
            async function wait(check) {
              for(let i=0;i<120;i++) { if (check()) return; await new Promise(resolve=>setTimeout(resolve,30)); }
              throw new Error('Timed out while showing '+viewerTitle.textContent);
            }
            grid.firstElementChild.click();
            await wait(()=>previewReady);
            if(attempts!==3 || viewerTitle.textContent!=='Photo 1') throw new Error('Busy or undecodable photo was not recovered');
            nextButton.click();
            await wait(()=>dialogBackdrop.classList.contains('show'));
            if(!dialogMessage.textContent.includes('prepare')) throw new Error('Missing preparation error');
            window.allowSecond=true;
            dialogCloseButton.click();
            viewerBody.querySelector('button').click();
            await wait(()=>previewReady && viewerTitle.textContent==='Photo 2');
            const displayed = viewerBody.querySelector('img');
            window.selectionVersion='2';
            await refreshPhotoAccess();
            if(viewerBody.querySelector('img')!==displayed || state.index!==1) throw new Error('Allowed photo was closed');
            window.canViewSecond=false;
            window.selectionVersion='3';
            await refreshPhotoAccess();
            if(state.activeItem || grid.children.length!==1) throw new Error('Removed photo remained open');
            return displayed.naturalWidth;
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? Int, 64)
    }

    func testViewerSelectsResolutionAndKeepsPositionOnDirectStreams() async throws {
        let web = try await openViewer(photos: false, fixture: """
            Object.defineProperty(window,'MediaSource',{value:undefined,configurable:true});
            Object.defineProperty(window,'ManagedMediaSource',{value:undefined,configurable:true});
            window.fetch=async()=>new Response(JSON.stringify({items:[1,2].map(n=>({id:String(n),type:'video',mediaPath:'/media/'+n,thumbnailPath:''})),hasMore:false}));
            """)
        defer { web.removeFromSuperview() }
        let result = try await web.callAsyncJavaScript("""
            const change = value => {videoResolution.value=value; videoResolution.dispatchEvent(new Event('change'));};
            const item = {...state.items[0],duration:45};
            openViewer(item);
            if(videoResolution.value!=='original' || livePlayback) throw new Error('Saved file default');
            const first=previewVideoElement;
            Object.defineProperties(first,{currentTime:{value:12},duration:{value:45},readyState:{value:4}});
            first.muted=true;
            change('1080');
            first.dispatchEvent(new Event('loadeddata'));
            if(previewReady) throw new Error('Replaced video marked the new stream ready');
            let url=new URL(previewVideoElement.src);
            if(url.searchParams.get('resolution')!=='1080' || url.searchParams.get('start')!=='12' ||
               !previewVideoElement.muted || previewVideoElement.autoplay) throw new Error('Gallery quality switch lost state');
            change('1440');
            url=new URL(previewVideoElement.src);
            if(url.searchParams.get('resolution')!=='1440' || url.searchParams.get('start')!=='12') throw new Error('2K switch');
            change('original');
            if(livePlayback || new URL(previewVideoElement.src).search) throw new Error('Original file unavailable');
            openViewer({...item,live:true,mediaPath:'/photos/media/example?layout=mono'});
            url=new URL(previewVideoElement.src);
            if(url.searchParams.get('resolution')!=='720' || url.searchParams.get('layout')!=='mono' || !videoResolution.options[0].hidden)
              throw new Error('Live default or layout lost');
            openViewer({id:'photo',type:'image',mediaPath:'/photo'});
            return videoResolution.closest('label').hidden;
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? Bool, true)
    }

    func testInterruptedVideoResumesFromTheCurrentPosition() async throws {
        let web = try await openViewer(photos: false, fixture: """
            window.fetch=async()=>new Response(JSON.stringify({items:[1,2].map(n=>({id:String(n),type:'video',mediaPath:'/movie/'+n,thumbnailPath:''})),hasMore:false}));
            """)
        defer { web.removeFromSuperview() }
        let result = try await web.callAsyncJavaScript("""
            let finished=false, failure=null;
            const starts=[];
            class Media extends Blob {
              static isTypeSupported(){return true;}
              readyState='open';
              addEventListener(name,fn){if(name==='sourceopen') setTimeout(fn,0);}
              addSourceBuffer(){return {buffered:{length:0},appendBuffer(){setTimeout(()=>this.onupdateend(),0);}};}
              endOfStream(){finished=true;}
            }
            Object.defineProperty(window,'MediaSource',{value:Media,configurable:true});
            window.fetch=async path=>{
              starts.push(Number(new URL(path).searchParams.get('start')));
              return starts.length===1 ? new Response(null,{status:503}) :
                new Response(new Uint8Array([1]),{headers:{'Content-Type':'video/mp4','X-Video-Duration':'30'}});
            };
            const video=Object.assign(new EventTarget(),{currentTime:5,paused:false,buffered:{length:0}});
            const player=startLiveStream(video,{duration:30,mediaPath:'/movie'},e=>{failure=e;});
            try {
              for(let i=0;i<120 && !finished && !failure;i++) await new Promise(r=>setTimeout(r,25));
              if(!finished || failure) throw new Error('Could not resume interrupted movie');
              return starts;
            } finally {player.dispose();}
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? [Double], [0, 4.5])
    }

    func testLivePlaybackBatchesTransportChunksAndCancelsReadAhead() async throws {
        let web = try await openViewer(photos: false, fixture: """
            window.fetch=async()=>new Response(JSON.stringify({items:[1,2].map(n=>({id:String(n),type:'video',mediaPath:'/movie/'+n,thumbnailPath:''})),hasMore:false}));
            """)
        defer { web.removeFromSuperview() }
        let checked = try await web.callAsyncJavaScript("""
            const abort = new AbortController();
            let count=0, batches=0, bytes=0;
            const source=new ReadableStream({pull(c) {
              if(count===160) c.close();
              else c.enqueue(new Uint8Array(8192).fill(count++));
            }});
            for await(const batch of liveVideoBatches(source,abort.signal)) {
              for(let i=0;i<batch.length;i++) if(batch[i]!==Math.floor((bytes+i)/8192)) throw new Error('Packet order changed');
              bytes+=batch.length; batches++;
              await new Promise(r=>setTimeout(r,6));
            }
            if(bytes!==160*8192 || batches>=20) throw new Error('Too many decoder appends: '+batches);
            let cancelled=false, reads=0;
            const endless=new ReadableStream({pull(c){reads++;c.enqueue(new Uint8Array(8192));},cancel(){cancelled=true;}});
            for await(const batch of liveVideoBatches(endless,abort.signal)) {
              await new Promise(r=>setTimeout(r,15));
              break;
            }
            return cancelled && reads<70 && !endless.locked;
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(checked as? Bool, true)
    }

    private func openViewer(photos: Bool, fixture: String) async throws -> WKWebView {
        let config = WKWebViewConfiguration()
        config.userContentController.addUserScript(WKUserScript(source: fixture, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 600, height: 440), configuration: config)
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first)
        window.addSubview(web)
        web.loadHTMLString(GalleryWebServer.galleryHTML(offersPhotos: true, showPhotos: photos, liveOnly: false),
                           baseURL: URL(string: "https://localhost/"))
        for _ in 0..<100 {
            if (try? await web.evaluateJavaScript("document.querySelectorAll('.card').length") as? Int) == 2 { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        return web
    }
}
